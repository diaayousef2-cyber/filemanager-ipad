import Foundation
import CGuard

#if os(Windows)
/// Foundation's path enumerator on Windows can continue skipping the *next sibling's*
/// children after skipDescendants(). Keep pending descent local to the last returned
/// entry. Never enter a skipped directory or a symbolic link merely to filter it later.
private final class PublicWindowsWalk: Sequence, IteratorProtocol {
    private struct Frame { let parent: String; var names: IndexingIterator<[String]> }
    private let root: URL
    private var frames: [Frame], pending: String?
    private(set) var fileAttributes: [FileAttributeKey: Any]?
    init?(_ url: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        root = url; frames = [Frame(parent: "", names: names.makeIterator())]
    }
    func skipDescendants() { pending = nil }
    func next() -> String? {
        if let child = pending {
            pending = nil
            if let names = try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(child).path) {
                frames.append(Frame(parent: child, names: names.makeIterator()))
            }
        }
        while !frames.isEmpty {
            let last = frames.count - 1
            guard let name = frames[last].names.next() else { frames.removeLast(); continue }
            let path = PublicPath.join(frames[last].parent, name)
            fileAttributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)
            if fileAttributes?[.type] as? FileAttributeType == .typeDirectory { pending = path }
            return path
        }
        return nil
    }
}
private func publicWalk(_ url: URL) -> PublicWindowsWalk? { PublicWindowsWalk(url) }
#else
private func publicWalk(_ url: URL) -> FileManager.DirectoryEnumerator? { FileManager.default.enumerator(atPath: url.path) }
#endif

/// Listing, searching and counting. None of this waits for the actor.
extension PublicStore {
    /// Only owned transfer directories are hidden from user-facing previews. A same-named
    /// ordinary folder stays visible. The underlying predicate fast-rejects ordinary names
    /// without consulting the file system.
    public nonisolated static func isManagedStage(_ directory: URL) -> Bool { VaultStore.isManagedStage(directory) }
    /// `hidden` also gives names that start with a dot, which are left out everywhere else.
    public nonisolated func list(_ path: String = "", hidden: Bool = false) async throws -> [PublicEntry] {
        if path.isEmpty { try ensureLibrary() }
        let directory = try folderURL(path)
        var keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        #if canImport(Darwin)
        keys.append(.addedToDirectoryDateKey)
        #endif
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: hidden ? [] : [.skipsHiddenFiles])
        // Each entry costs several file-system calls: a folder of thousands is read on several cores.
        let width = 64
        let wanted = Set(keys)
        let parts = try Parallel.map((urls.count + width - 1) / width) { part in
            urls[(part * width)..<min(urls.count, (part + 1) * width)].compactMap { Self.entry($0, in: path, keys: wanted) }
        }
        try Task.checkCancellation()
        return parts.flatMap { $0 }
    }
    private typealias ListedFields = (identity: PublicFileIdentity?, size: Int64, modified: Date?)
    /// Preserve prefetched metadata on Apple and Windows. Linux's statx birth time and mtime
    /// must come from the same snapshot used by subsequent identity and revision checks.
    private static func listedFields(_ url: URL, folder: Bool, _ prefetched: @autoclosure () -> ListedFields) -> ListedFields? {
        #if os(Linux)
        guard let current = PublicFileIdentity.linuxMetadata(url), current.folder == folder else { return nil }
        return (current.identity, current.size, current.modified)
        #else
        return prefetched()
        #endif
    }
    /// Finder/Files can rename a sibling between enumeration and stat; a single unavailable
    /// file must not blank the whole folder.
    private static func entry(_ url: URL, in folder: String, keys: Set<URLResourceKey>) -> PublicEntry? {
        guard let v = try? url.resourceValues(forKeys: keys), v.isSymbolicLink != true, v.isDirectory == true || v.isRegularFile == true else { return nil }
        let name = url.lastPathComponent, isFolder = v.isDirectory == true
        guard (try? PathPolicy.existing(name)) != nil, !isFolder || !name.hasPrefix(".FileManager-") || !VaultStore.isManagedStage(url) else { return nil }
        guard let fields = listedFields(url, folder: isFolder, (PublicFileIdentity.read(url), Int64(v.fileSize ?? 0), v.contentModificationDate)) else { return nil }
        let kind = isFolder ? FileKind.folder : FileKind(extension: url.pathExtension)
        var entry = PublicEntry(path: join(folder, name), name: name, folder: isFolder, size: isFolder ? 0 : fields.size,
                                modified: fields.modified ?? .distantPast, anchor: folder.isEmpty && isAnchor(name), created: v.creationDate,
                                childCount: isFolder ? visibleChildren(url, identity: fields.identity, modified: fields.modified) : nil,
                                thumbnail: ItemAttributes.thumbnail(at: url.path, video: kind == .video, image: kind == .image),
                                identity: fields.identity, annotation: ItemAttributes.annotation(at: url.path))
        #if canImport(Darwin)
        entry.added = v.addedToDirectoryDate
        #endif
        return entry
    }
    /// The visible subfolders of a folder, for the destination picker, with their colors.
    public nonisolated func folders(in path: String, hidden: Bool = false) async throws -> [PublicFolder] {
        let directory = try folderURL(path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: hidden ? [] : [.skipsHiddenFiles])
        var result: [PublicFolder] = []
        for (i, url) in urls.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            let name = url.lastPathComponent
            guard hidden || !name.hasPrefix("."), let v = try? url.resourceValues(forKeys: keys), v.isDirectory == true, v.isSymbolicLink != true,
                  !name.hasPrefix(".FileManager-") || !VaultStore.isManagedStage(url) else { continue }
            let path = Self.join(path, name)
            if (try? PathPolicy.existing(path)) != nil { result.append(PublicFolder(path: path, name: name, folderTone: ItemAttributes.annotation(at: url.path)?.folderTone)) }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// No file attributes are read. A name-collision preview must reserve *every* sibling
    /// (including hidden/staging names), even though those names aren't presented as files.
    public nonisolated func names(in folder: String, includingHidden: Bool = false) async throws -> [String] {
        let directory = try folderURL(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return includingHidden ? names : names.filter { !$0.hasPrefix(".") }
    }
    /// The names among `names` already used in `folder`, compared like the file system does,
    /// each with the name the existing item really has (its letter case may differ).
    public nonisolated func existingNames(_ names: [String], in folder: String) async throws -> [String: String] {
        let directory = try folderURL(folder)
        var taken: [String: String] = [:]
        var present: [String: String]?, ambiguous = Set<String>()
        for name in names where !name.contains("/") && (try? PathPolicy.existing(name)) != nil {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else { continue }
            if present == nil {
                let listed = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                var indexed: [String: String] = [:]
                indexed.reserveCapacity(listed.count)
                for actual in listed {
                    let key = Self.fileSystemKey(actual)
                    if indexed.updateValue(actual, forKey: key) != nil { ambiguous.insert(key) }
                }
                present = indexed
            }
            let key = Self.fileSystemKey(name)
            // On a case-sensitive volume both spellings may exist. The path actually
            // resolved above, so never return a different sibling from the folded index.
            taken[name] = ambiguous.contains(key) ? name : (present?[key] ?? name)
        }
        return taken
    }
    /// Every regular file in the library. Saved adaptive streams count as one entry. Without `details` no file is asked for
    /// its thumbnail choice.
    public nonisolated func allFiles(hidden: Bool = false, details: Bool = true) async throws -> [PublicEntry] {
        try ensureLibrary()
        return try walk(root: "", files: true, folders: false, hidden: hidden, details: details)
    }
    /// One scan-only enumeration. Ordinary files do not read thumbnail/description
    /// xattrs; only directories collect artwork links, and only true matches need
    /// detailed file metadata before bulk selection.
    public nonisolated func duplicateCatalog() async throws -> DuplicateCatalog<PublicEntry> {
        try ensureLibrary()
        var artwork: [PlaylistReference] = [], complete = true
        let records = try walk(root: "", files: true, folders: false, details: false, scanArtwork: { source in
            if let source { artwork.append(source) } else { complete = false }
        })
        let roots = Set(records.compactMap { DuplicatePackages.isManifest($0.name) ? Self.fileSystemKey(Self.parent(of: $0.path)) : nil })
        guard !roots.isEmpty else { return DuplicateCatalog(files: records, protectedCount: 0, artworkSources: artwork, artworkComplete: complete) }
        let files = records.filter { !DuplicatePackages.underProtectedFolder($0.path, roots: roots) }
        return DuplicateCatalog(files: files, protectedCount: records.count - files.count, artworkSources: artwork, artworkComplete: complete)
    }
    /// On-demand repair: scan names and filesystem identities, never file
    /// bytes. Stop as soon as every requested original has been found.
    public nonisolated func findAlbumOriginals(_ identities: Set<PublicFileIdentity>) throws -> [PublicFileIdentity: String] {
        try albumOriginalSearch(identities).paths
    }
    /// Budget exhaustion is not an error in the already verified part of
    /// this result. It also does not prove that unvisited originals were deleted.
    public nonisolated func albumOriginalSearch(_ identities: Set<PublicFileIdentity>, limit: Int = 500_000, published: Bool = false) throws -> (paths: [PublicFileIdentity: String], complete: Bool) {
        guard !identities.isEmpty else { return ([:], true) }
        try Task.checkCancellation()
        guard let enumerator = publicWalk(root) else { throw FMError.invalidData }
        let inodes = Set(identities.map(\.inode))
        var found: [PublicFileIdentity: String] = [:], visited = 0
        for case let relative as String in enumerator {
            let path = PublicPath.enumerated(relative)
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            guard visited <= limit else { return (found, false) }
            let attributes = enumerator.fileAttributes ?? [:]
            if (path as NSString).lastPathComponent.hasPrefix(".") || attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                enumerator.skipDescendants(); continue
            }
            guard let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value, inodes.contains(inode),
                  let safe = try? PathPolicy.child(path, of: root),
                  let identity = published ? PublishedDownload.identity(at: safe) : PublicFileIdentity.read(safe),
                  identities.contains(identity) else { continue }
            found[identity] = path
            if found.count == identities.count { break }
        }
        return (found, true)
    }
    /// Names containing the query below `folder`, including folders.
    public nonisolated func search(_ query: String, in folder: String = "", limit: Int = 2_000, kinds: Set<FileKind>? = nil, hidden: Bool = false) async throws -> [PublicEntry] {
        let matcher = TextMatcher(query)
        guard !matcher.isEmpty, limit > 0, kinds?.isEmpty != true else { return [] }
        return try walk(root: folder, files: true, folders: true, limit: limit, kinds: kinds, hidden: hidden, annotationQuery: matcher, nameFilter: matcher.matches)
    }
    /// Folders whose names contain the query, for the destination picker.
    public nonisolated func searchFolders(_ query: String, limit: Int = 300, hidden: Bool = false) async throws -> [PublicFolder] {
        let matcher = TextMatcher(query)
        guard !matcher.isEmpty, limit > 0 else { return [] }
        return try walk(root: "", files: false, folders: true, limit: limit, hidden: hidden, details: false, nameFilter: matcher.matches)
            .map { PublicFolder(path: $0.path, name: $0.name, folderTone: ItemAttributes.annotation(at: root.appendingPathComponent($0.path).path)?.folderTone) }
    }
    /// Shared enumerator: skips hidden names and links, and reads metadata only for candidates.
    private nonisolated func walk(root folder: String, files: Bool, folders: Bool, limit: Int = .max,
                                  kinds: Set<FileKind>? = nil, hidden: Bool = false, details: Bool = true, annotationQuery: TextMatcher? = nil, scanArtwork: ((PlaylistReference?) -> Void)? = nil, nameFilter: (String) -> Bool = { _ in true }) throws -> [PublicEntry] {
        let base = try folderURL(folder)
        guard let enumerator = publicWalk(base) else { throw FMError.invalidData }
        var result: [PublicEntry] = [], visited = 0
        let wantFolders = folders && kinds?.contains(.folder) != false
        let wantStreams = files && kinds?.contains(.video) != false
        for case let entry as String in enumerator {
            let relative = PublicPath.enumerated(entry)
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            let attributes = enumerator.fileAttributes ?? [:]
            let type = attributes[.type] as? FileAttributeType
            let name = (relative as NSString).lastPathComponent
            if (!hidden && name.hasPrefix(".")) || type == .typeSymbolicLink { enumerator.skipDescendants(); continue }
            let path = Self.join(folder, relative)
            guard (try? PathPolicy.existing(path)) != nil else { enumerator.skipDescendants(); continue }
            let url = base.appendingPathComponent(relative)
            let directory = type == .typeDirectory
            if directory, name.hasPrefix(".FileManager-"), VaultStore.isManagedStage(url) { enumerator.skipDescendants(); continue }
            if directory, let scanArtwork {
                do { if let cover = try ItemAttributes.strictAnnotation(at: url.path, kind: .folder)?.folderArtwork { scanArtwork(cover.source) } }
                catch { scanArtwork(nil) }
            }
            let maybeBundle = directory && name.contains("-offline") && name.range(of: #"-offline(?: \(\d+\))?$"#, options: .regularExpression) != nil
            if directory {
                // Continue enumeration into ordinary directories without
                // reading their xattrs/child counts when only files qualify.
                if !wantFolders && !maybeBundle { continue }
            } else if type != .typeRegular || !files || kinds?.contains(FileKind(extension: (name as NSString).pathExtension)) == false { continue }
            let annotation = annotationQuery == nil ? nil : ItemAttributes.annotation(at: url.path)
            let matches = nameFilter(name) || (annotationQuery.map { annotation?.note.map($0.matches) == true } ?? false)
            if type == .typeDirectory {
                if wantFolders, matches, let fields = Self.listedFields(url, folder: true, (PublicFileIdentity(attributes: attributes), 0, attributes[.modificationDate] as? Date)) {
                    result.append(PublicEntry(path: path, name: name, folder: true, size: 0, modified: fields.modified ?? .distantPast,
                                              anchor: !path.contains("/") && Self.isAnchor(name), created: attributes[.creationDate] as? Date,
                                              childCount: details ? Self.visibleChildren(url, identity: fields.identity, modified: fields.modified) : nil,
                                              identity: fields.identity, annotation: annotation))
                    if result.count >= limit { break }
                }
                // App-saved adaptive streams behave as one playable item rather
                // than filling search results with thousands of segments.
                if maybeBundle,
                   let manifest = ["Play.m3u8", "Play.mpd"].first(where: { Self.isRegularFile(url.appendingPathComponent($0)) }) {
                    enumerator.skipDescendants()
                    let file = url.appendingPathComponent(manifest)
                    guard wantStreams else { continue }
                    let manifestAnnotation = annotationQuery == nil ? nil : ItemAttributes.annotation(at: file.path)
                    let manifestMatches = annotationQuery.map { manifestAnnotation?.note.map($0.matches) == true } ?? false
                    guard files, matches || nameFilter(manifest) || manifestMatches,
                          let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey]),
                          let fields = Self.listedFields(file, folder: false, (PublicFileIdentity.read(file), Int64(values.fileSize ?? 0), values.contentModificationDate)) else { continue }
                    result.append(PublicEntry(path: path + "/" + manifest, name: manifest, folder: false, size: fields.size,
                                              modified: fields.modified ?? .distantPast, anchor: false, created: values.creationDate,
                                              thumbnail: details ? ItemAttributes.thumbnail(at: file.path, video: true) : nil, identity: fields.identity, annotation: manifestAnnotation))
                    if result.count >= limit { break }
                }
                continue
            }
            guard files, type == .typeRegular, matches,
                  let fields = Self.listedFields(url, folder: false, (PublicFileIdentity(attributes: attributes), (attributes[.size] as? NSNumber)?.int64Value ?? 0, attributes[.modificationDate] as? Date)) else { continue }
            result.append(PublicEntry(path: path, name: name, folder: false, size: fields.size,
                                      modified: fields.modified ?? .distantPast, anchor: false, created: attributes[.creationDate] as? Date,
                                      thumbnail: details ? ItemAttributes.thumbnail(at: url.path, video: FileKind(extension: ExplorerArrangement.pathExtension(name)) == .video, image: FileKind(extension: ExplorerArrangement.pathExtension(name)) == .image) : nil, identity: fields.identity, annotation: annotation))
            if result.count >= limit { break }
        }
        return result
    }
    /// Totals for a folder or a single file. Hidden content and links are excluded.
    public nonisolated func statistics(_ path: String) async throws -> FolderStatistics {
        try Self.statistics(at: try folderURL(path))
    }
    /// Totals for an item waiting in Recently Deleted.
    public nonisolated func statistics(trashed id: UUID) async throws -> FolderStatistics {
        try Self.statistics(at: trashEntry(id).payload)
    }
    private static func statistics(at url: URL) throws -> FolderStatistics {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        guard values.isDirectory == true else { return FolderStatistics(files: 1, bytes: Int64(values.fileSize ?? 0)) }
        guard let enumerator = publicWalk(url) else { throw FMError.invalidData }
        var stats = FolderStatistics(), visited = 0
        for case let relative as String in enumerator {
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            let attributes = enumerator.fileAttributes ?? [:]
            let type = attributes[.type] as? FileAttributeType
            if (relative as NSString).lastPathComponent.hasPrefix(".") || type == .typeSymbolicLink { enumerator.skipDescendants(); continue }
            if type == .typeDirectory { stats.folders += 1 }
            else if type == .typeRegular { try stats.addFile(bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0) }
        }
        return stats
    }
    private final class ChildCounts: @unchecked Sendable {
        let values = NSCache<NSString, NSNumber>()
        init() { values.countLimit = 2_048 }
    }
    private static let childCounts = ChildCounts()
    /// How many items a folder shows, counted once per state of the folder.
    public static func visibleChildren(_ url: URL, identity: PublicFileIdentity? = nil, modified: Date? = nil) -> Int? {
        let key: NSString? = identity.flatMap { identity in
            modified.map { "\(identity.device):\(identity.inode):\(identity.created.timeIntervalSinceReferenceDate):\($0.timeIntervalSinceReferenceDate)" as NSString }
        }
        if let key, let cached = childCounts.values.object(forKey: key) { return cached.intValue }
        let counted = url.withUnsafeFileSystemRepresentation { $0.map(fm_visible_children) ?? -1 }
        guard counted >= 0 else { return nil }
        let count = Int(counted)
        if let key { childCounts.values.setObject(NSNumber(value: count), forKey: key) }
        return count
    }
}
