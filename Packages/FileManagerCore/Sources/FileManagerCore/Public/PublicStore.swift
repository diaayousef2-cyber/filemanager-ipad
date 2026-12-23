import Foundation
import Darwin
import CGuard

/// The name and identity that the producer actually published. Reading only
/// the pathname later could bind Undo to a different file put there by Files.
public struct PublicPublication: Equatable, Sendable {
    public let path: String
    public let identity: PublicFileIdentity
    public let displacedTrash: UUID?
    init(path: String, identity: PublicFileIdentity, displacedTrash: UUID? = nil) {
        self.path = path; self.identity = identity; self.displacedTrash = displacedTrash
    }
}

public struct PublicEntry: Identifiable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var folder: Bool
    public var size: Int64
    public var modified: Date
    public var anchor: Bool
    public var created: Date?
    public var identity: PublicFileIdentity?
    /// Visible children, for folders.
    public var childCount: Int?
    /// The video's chosen thumbnail; nil is automatic.
    public var thumbnail: ThumbnailChoice?
    public var annotation: ItemAnnotation?
    /// When the item arrived in its folder (APFS "date added"): import, save or move.
    public var added: Date?
    public init(path: String, name: String, folder: Bool, size: Int64, modified: Date, anchor: Bool, created: Date? = nil,
                childCount: Int? = nil, thumbnail: ThumbnailChoice? = nil, identity: PublicFileIdentity? = nil, annotation: ItemAnnotation? = nil) {
        self.path = path; self.name = name; self.folder = folder; self.size = size; self.modified = modified; self.anchor = anchor
        self.created = created; self.childCount = childCount; self.thumbnail = thumbnail; self.identity = identity; self.annotation = annotation
    }
    public var kind: FileKind { folder ? .folder : FileKind(extension: (name as NSString).pathExtension) }
}

/// A file revision for destructive actions based on an earlier scan.
public struct PublicFileRevision: Equatable, Sendable {
    public let identity: PublicFileIdentity
    public let size: Int64
    public let modified: Date
    public let observation: DuplicateFileStamp?
    public init(identity: PublicFileIdentity, size: Int64, modified: Date, observation: DuplicateFileStamp? = nil) {
        self.identity = identity; self.size = size; self.modified = modified; self.observation = observation
    }
    public func matches(_ url: URL) -> Bool {
        if let observation { return observation.describes(identity, size: size, modified: modified) && observation.matches(url) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              PublicFileIdentity(attributes: attributes) == identity,
              (attributes[.size] as? NSNumber)?.int64Value == size,
              attributes[.modificationDate] as? Date == modified else { return false }
        return true
    }
}

/// An item waiting in the public Recently Deleted folder.
public struct TrashedEntry: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// Where the item lived, relative to the library root.
    public let originalPath: String
    public let date: Date
    public let folder: Bool
    public let size: Int64
    public var kind: FileKind { folder ? .folder : FileKind(extension: (name as NSString).pathExtension) }
}

private struct TrashRecord: Codable { var path: String; var date: Date }
/// A batch rename in progress, written before the first move so an interruption is
/// finished at the next launch instead of leaving items under hidden temporary names.
private struct RenameIntent: Codable {
    struct Step: Codable { var interim: String; var original: String; var target: String }
    var steps: [Step]
}

/// A folder for the destination picker.
public struct PublicFolder: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
}

/// The public library: ordinary files directly in the app's Documents folder, visible in the
/// Files app and to a computer (Finder or iTunes file sharing), and editable there while the
/// app runs. Nothing else lives in Documents: Recently Deleted and rename records are kept in
/// Application Support.
///
/// Reads never wait for the actor, so listing, searching and Get Info stay instant while a long
/// copy runs. The actor only serializes the short steps that pick a name and publish an item,
/// so two operations can never choose the same name; copying, zipping and deleting large trees
/// happen outside it.
public actor PublicStore {
    public nonisolated let root: URL
    /// Recently Deleted lives beside the library so it never appears inside it.
    public let trashRoot: URL
    private var checkedRenames = false
    private nonisolated var renamesRoot: URL { trashRoot.deletingLastPathComponent().appendingPathComponent("Renames", isDirectory: true) }
    // Display reads are deliberately forgiving; a mutation must distinguish a
    // missing xattr from an I/O failure. The injectable reader is used only
    // for explicit edits, never for hot directory listings or previews.
    private nonisolated let readMutationAttribute: @Sendable (String, String) throws -> Data?
    public init(root: URL, trash: URL) {
        self.root = root; trashRoot = trash
        readMutationAttribute = { try ItemAttributes.strictGet($0, at: $1) }
    }
    init(root: URL, trash: URL, readingMutationAttribute: @escaping @Sendable (String, String) throws -> Data?) {
        self.root = root; trashRoot = trash; readMutationAttribute = readingMutationAttribute
    }
    /// Creates the library and its standard folders, and finishes renames an interruption left
    /// half done (once per launch).
    public func prepare() throws {
        try ensureLibrary()
        if !checkedRenames { checkedRenames = finishInterruptedRenames() }
    }
    /// The library folder and the standard folders exist (recreated when removed elsewhere).
    private nonisolated func ensureLibrary() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let rootFlags = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootFlags.isDirectory == true, rootFlags.isSymbolicLink != true else { throw FMError.invalidPath }
        for name in FolderSequence.anchors {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard v.isDirectory == true, v.isSymbolicLink != true else { throw FMError.invalidPath }
            } else { try? fm.createDirectory(at: url, withIntermediateDirectories: false) }
        }
    }
    /// Completes batch renames that an interruption left half done: every item reaches its
    /// new name, or its old one when that is taken, or a free name beside it. Nothing stays
    /// under a hidden temporary name.
    private func finishInterruptedRenames() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: renamesRoot.path) else { return true }
        guard let names = try? fm.contentsOfDirectory(atPath: renamesRoot.path) else { return false }
        var completed = true
        for name in names where name.hasSuffix(".json") {
            let file = renamesRoot.appendingPathComponent(name)
            do {
                let data = try BoundedIO.read(file, limit: 16 * 1_048_576)
                let intent = try JSONDecoder().decode(RenameIntent.self, from: data)
                for step in intent.steps {
                    let interim = try PathPolicy.child(step.interim, of: root)
                    guard fm.fileExists(atPath: interim.path) else { continue }
                    let folder = interim.deletingLastPathComponent()
                    let candidates = try [step.target, step.original].map { try PathPolicy.child($0, of: root) }
                    if let free = candidates.first(where: { !fm.fileExists(atPath: $0.path) }) {
                        try fm.moveItem(at: interim, to: free)
                    } else {
                        let original = (step.original as NSString).lastPathComponent
                        let free = try FileNaming.unique(original, folder: Self.isDirectory(interim)) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
                        try fm.moveItem(at: interim, to: folder.appendingPathComponent(free))
                    }
                }
                for directory in Set(try intent.steps.map { try PathPolicy.child($0.original, of: root).deletingLastPathComponent() }) {
                    try FileSystemSupport.synchronizeDirectory(directory)
                }
                try fm.removeItem(at: file)
                try FileSystemSupport.synchronizeDirectory(renamesRoot)
            } catch { completed = false }
        }
        return completed
    }

    // MARK: Reading (never waits for the actor)

    public nonisolated func list(_ path: String = "") async throws -> [PublicEntry] {
        if path.isEmpty { try ensureLibrary() }
        let directory = path.isEmpty ? root : try PathPolicy.child(path, of: root)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var result: [PublicEntry] = []
        result.reserveCapacity(urls.count)
        for (index, url) in urls.enumerated() {
            if index & 255 == 255 { try Task.checkCancellation() }
            // Finder/Files can rename a sibling between enumeration and
            // stat; a single unavailable file must not blank the whole folder.
            guard let v = try? url.resourceValues(forKeys: Set(keys)),
                  v.isSymbolicLink != true, v.isDirectory == true || v.isRegularFile == true else { continue }
            let name = url.lastPathComponent, folder = v.isDirectory == true
            guard (try? PathPolicy.filename(name)) != nil else { continue }
            let identity = PublicFileIdentity.read(url)
            let thumbnail = ItemAttributes.thumbnail(at: url.path, video: !folder && FileKind(extension: url.pathExtension) == .video, image: !folder && FileKind(extension: url.pathExtension) == .image)
            var entry = PublicEntry(path: Self.join(path, name), name: name, folder: folder, size: folder ? 0 : Int64(v.fileSize ?? 0),
                                    modified: v.contentModificationDate ?? .distantPast, anchor: path.isEmpty && Self.isAnchor(name), created: v.creationDate,
                                    childCount: folder ? Self.visibleChildren(url, identity: identity, modified: v.contentModificationDate) : nil, thumbnail: thumbnail, identity: identity, annotation: ItemAttributes.annotation(at: url.path))
            entry.added = v.addedToDirectoryDate
            result.append(entry)
        }
        return result
    }
    /// The visible subfolders of a folder, for the destination picker. Reads names only.
    public nonisolated func folders(in path: String) async throws -> [PublicFolder] {
        let directory = path.isEmpty ? root : try PathPolicy.child(path, of: root)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        var result: [PublicFolder] = []
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory == true, v.isSymbolicLink != true else { continue }
            let path = Self.join(path, url.lastPathComponent)
            if (try? PathPolicy.validate(path)) != nil { result.append(PublicFolder(path: path, name: url.lastPathComponent)) }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// The visible names in a folder, nothing else read.
    public nonisolated func names(in folder: String) async throws -> [String] {
        let directory = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasPrefix(".") }
    }
    /// The names among `names` already used in `folder`, compared like the file system does,
    /// each with the name the existing item really has (its letter case may differ).
    public nonisolated func existingNames(_ names: [String], in folder: String) async throws -> [String: String] {
        let directory = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        var taken: [String: String] = [:]
        var present: [String: String]?
        for name in names where (try? PathPolicy.filename(name)) != nil {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else { continue }
            if present == nil {
                let listed = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                present = Dictionary(listed.map { (Self.fileSystemKey($0), $0) }, uniquingKeysWith: { first, _ in first })
            }
            taken[name] = present?[Self.fileSystemKey(name)] ?? name
        }
        return taken
    }
    /// How APFS on iPad compares names: without case, with Unicode normalization.
    static func fileSystemKey(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }
    /// Resolves a library path to a file URL. It reads no actor state, so opening a
    /// file never waits for a long copy or import to finish.
    public nonisolated func fileURL(_ path: String) throws -> URL { try PathPolicy.child(path, of: root) }
    /// Every regular file in the library. Saved adaptive streams count as one entry.
    public nonisolated func allFiles() async throws -> [PublicEntry] {
        try ensureLibrary()
        return try walk(root: "", files: true, folders: false)
    }
    /// One scan-only enumeration. Ordinary files do not read thumbnail/description
    /// xattrs; only directories collect artwork links, and only true matches need
    /// detailed file metadata before bulk selection.
    public nonisolated func duplicateCatalog() async throws -> DuplicateCatalog<PublicEntry> {
        try ensureLibrary()
        var artwork: [PlaylistReference] = [], complete = true
        let records = try walk(root: "", files: true, folders: false, scanArtwork: { source in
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
    public nonisolated func albumOriginalSearch(_ identities: Set<PublicFileIdentity>, limit: Int = 500_000) throws -> (paths: [PublicFileIdentity: String], complete: Bool) {
        guard !identities.isEmpty else { return ([:], true) }
        try Task.checkCancellation()
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { throw FMError.invalidData }
        let inodes = Set(identities.map(\.inode))
        var found: [PublicFileIdentity: String] = [:], visited = 0
        for case let path as String in enumerator {
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            guard visited <= limit else { return (found, false) }
            let attributes = enumerator.fileAttributes ?? [:]
            if (path as NSString).lastPathComponent.hasPrefix(".") || attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                enumerator.skipDescendants(); continue
            }
            guard let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value, inodes.contains(inode),
                  let safe = try? PathPolicy.child(path, of: root), let identity = PublicFileIdentity.read(safe), identities.contains(identity) else { continue }
            found[identity] = path
            if found.count == identities.count { break }
        }
        return (found, true)
    }
    /// Names containing the query below `folder`, including folders.
    public nonisolated func search(_ query: String, in folder: String = "", limit: Int = 2_000, kinds: Set<FileKind>? = nil) async throws -> [PublicEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0, kinds?.isEmpty != true else { return [] }
        return try walk(root: folder, files: true, folders: true, limit: limit, kinds: kinds, annotationQuery: needle, nameFilter: { $0.localizedStandardContains(needle) })
    }
    /// Folders whose names contain the query, for the destination picker.
    public nonisolated func searchFolders(_ query: String, limit: Int = 300) async throws -> [PublicFolder] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0 else { return [] }
        return try walk(root: "", files: false, folders: true, limit: limit, nameFilter: { $0.localizedStandardContains(needle) })
            .map { PublicFolder(path: $0.path, name: $0.name) }
    }
    /// Shared enumerator: skips hidden names and links, and reads metadata only for candidates.
    private nonisolated func walk(root folder: String, files: Bool, folders: Bool, limit: Int = .max,
                                  kinds: Set<FileKind>? = nil, annotationQuery: String? = nil, scanArtwork: ((PlaylistReference?) -> Void)? = nil, nameFilter: (String) -> Bool = { _ in true }) throws -> [PublicEntry] {
        let base = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        guard let enumerator = FileManager.default.enumerator(atPath: base.path) else { throw FMError.invalidData }
        var result: [PublicEntry] = [], visited = 0
        let wantFolders = folders && kinds?.contains(.folder) != false
        let wantStreams = files && kinds?.contains(.video) != false
        for case let relative as String in enumerator {
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            guard visited <= 500_000 else { throw FMError.tooLarge }
            let attributes = enumerator.fileAttributes ?? [:]
            let type = attributes[.type] as? FileAttributeType
            let name = (relative as NSString).lastPathComponent
            if name.hasPrefix(".") || type == .typeSymbolicLink { enumerator.skipDescendants(); continue }
            let path = Self.join(folder, relative)
            guard (try? PathPolicy.validate(path)) != nil else { enumerator.skipDescendants(); continue }
            let url = base.appendingPathComponent(relative)
            let directory = type == .typeDirectory
            if directory, let scanArtwork {
                do { if let cover = try ItemAttributes.strictAnnotation(at: url.path, kind: .folder)?.folderArtwork { scanArtwork(cover.source) } }
                catch { scanArtwork(nil) }
            }
            let maybeBundle = directory && name.range(of: #"-offline(?: \(\d+\))?$"#, options: .regularExpression) != nil
            if directory {
                // Continue enumeration into ordinary directories without
                // reading their xattrs/child counts when only files qualify.
                if !wantFolders && !maybeBundle { continue }
            } else if type != .typeRegular || !files || kinds?.contains(FileKind(extension: (name as NSString).pathExtension)) == false { continue }
            let annotation = annotationQuery == nil ? nil : ItemAttributes.annotation(at: url.path)
            let matches = nameFilter(name) || (annotationQuery.map { annotation?.note?.localizedStandardContains($0) == true } ?? false)
            if type == .typeDirectory {
                if wantFolders, matches {
                    result.append(PublicEntry(path: path, name: name, folder: true, size: 0, modified: attributes[.modificationDate] as? Date ?? .distantPast,
                                              anchor: !path.contains("/") && Self.isAnchor(name), created: attributes[.creationDate] as? Date,
                                              childCount: Self.visibleChildren(url, identity: PublicFileIdentity(attributes: attributes), modified: attributes[.modificationDate] as? Date),
                                              identity: PublicFileIdentity(attributes: attributes), annotation: annotation))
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
                    let manifestMatches = annotationQuery.map { manifestAnnotation?.note?.localizedStandardContains($0) == true } ?? false
                    guard files, matches || nameFilter(manifest) || manifestMatches,
                          let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey]) else { continue }
                    result.append(PublicEntry(path: path + "/" + manifest, name: manifest, folder: false, size: Int64(values.fileSize ?? 0),
                                              modified: values.contentModificationDate ?? .distantPast, anchor: false, created: values.creationDate,
                                              thumbnail: scanArtwork == nil ? ItemAttributes.thumbnail(at: file.path, video: true) : nil, identity: PublicFileIdentity.read(file), annotation: manifestAnnotation))
                    if result.count >= limit { break }
                }
                continue
            }
            guard files, type == .typeRegular, matches else { continue }
            result.append(PublicEntry(path: path, name: name, folder: false, size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                                      modified: attributes[.modificationDate] as? Date ?? .distantPast, anchor: false, created: attributes[.creationDate] as? Date,
                                      thumbnail: scanArtwork == nil ? ItemAttributes.thumbnail(at: url.path, video: FileKind(extension: ExplorerArrangement.pathExtension(name)) == .video, image: FileKind(extension: ExplorerArrangement.pathExtension(name)) == .image) : nil, identity: PublicFileIdentity(attributes: attributes), annotation: annotation))
            if result.count >= limit { break }
        }
        return result
    }
    /// Totals for a folder or a single file. Hidden content and links are excluded.
    public nonisolated func statistics(_ path: String) async throws -> FolderStatistics {
        try Self.statistics(at: path.isEmpty ? root : try PathPolicy.child(path, of: root))
    }
    /// Totals for an item waiting in Recently Deleted.
    public nonisolated func statistics(trashed id: UUID) async throws -> FolderStatistics {
        try Self.statistics(at: trashEntry(id).payload)
    }
    private static func statistics(at url: URL) throws -> FolderStatistics {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        guard values.isDirectory == true else { return FolderStatistics(files: 1, bytes: Int64(values.fileSize ?? 0)) }
        guard let enumerator = FileManager.default.enumerator(atPath: url.path) else { throw FMError.invalidData }
        var stats = FolderStatistics(), visited = 0
        for case let relative as String in enumerator {
            visited += 1
            if visited & 255 == 0 { try Task.checkCancellation() }
            guard visited <= 1_000_000 else { throw FMError.tooLarge }
            let attributes = enumerator.fileAttributes ?? [:]
            let type = attributes[.type] as? FileAttributeType
            if (relative as NSString).lastPathComponent.hasPrefix(".") || type == .typeSymbolicLink { enumerator.skipDescendants(); continue }
            if type == .typeDirectory { stats.folders += 1 }
            else if type == .typeRegular { stats.files += 1; stats.bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0 }
        }
        return stats
    }

    // MARK: Creating

    @discardableResult
    public func createFolder(_ name: String, in path: String, uniquing: Bool = false) throws -> String {
        try createFolderPublication(name, in: path, uniquing: uniquing).path
    }
    public func createFolderPublication(_ name: String, in path: String, uniquing: Bool = false) throws -> PublicPublication {
        try PathPolicy.filename(name)
        let directory = path.isEmpty ? root : try PathPolicy.child(path, of: root)
        guard Self.isDirectory(directory) else { throw FMError.invalidPath }
        let destination = try PathPolicy.child(Self.join(path, name), of: root)
        if !uniquing, FileManager.default.fileExists(atPath: destination.path) { throw FMError.conflict }
        let staged = try StagingArea.freshURL()
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        defer { if Self.isDirectory(staged) { try? FileManager.default.removeItem(at: staged) } }
        if uniquing { return try publishWitnessed(staged, named: name, in: path, style: .number) }
        guard let identity = PublicFileIdentity.read(staged) else { throw FMError.invalidData }
        do { try Self.renameExclusively(staged, to: destination) }
        catch let error as POSIXError where error.code == .EEXIST { throw FMError.conflict }
        try FileSystemSupport.synchronizeDirectory(directory)
        return PublicPublication(path: Self.join(path, name), identity: identity)
    }
    /// Copies a file or folder into the library, keeping both when the name is taken. The copy
    /// runs outside the actor; only publishing it under a free name runs inside.
    @discardableResult
    public nonisolated func importFile(_ source: URL, in path: String, consumingCopy owned: PublicFileIdentity? = nil) async throws -> String {
        try await importPublication(source, in: path, consumingCopy: owned).path
    }
    public nonisolated func importPublication(_ source: URL, in path: String, consumingCopy owned: PublicFileIdentity? = nil) async throws -> PublicPublication {
        try PathPolicy.filename(source.lastPathComponent)
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else {
            throw FMError.unsupported("Only files and folders can be imported.")
        }
        let directory = path.isEmpty ? root : try PathPolicy.child(path, of: root)
        if let owned, try acceptsDisposableCopy(source, identity: owned, destination: directory) {
            // The picker already made this private copy. Rename it into place instead
            // of allocating and writing a second multi-GB temporary payload.
            try Task.checkCancellation()
            return try await publishWitnessed(source, named: source.lastPathComponent, in: path, style: .number, expectedSource: owned)
        }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        try FileManager.default.copyItem(at: source, to: pending)
        try Task.checkCancellation()
        return try await publishWitnessed(pending, named: source.lastPathComponent, in: path, style: .number)
    }
    /// Ownership comes only from our private staging or a system-provided import
    /// copy, never a Files URL opened in place. A live library or Trash path is
    /// never consumable even if a caller accidentally supplies an identity for it.
    private nonisolated func acceptsDisposableCopy(_ source: URL, identity: PublicFileIdentity, destination: URL) throws -> Bool {
        guard PublicFileIdentity.read(source) == identity else { throw FMError.conflict }
        let parts = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        for protected in [root, trashRoot] {
            let base = protected.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
            guard !parts.starts(with: base), !base.starts(with: parts) else { throw FMError.invalidPath }
        }
        return PublicFileIdentity.read(destination)?.device == identity.device
    }

    /// Replaces exactly the item that was on screen when Replace was confirmed.
    /// Copies are completed outside the actor. If an import's source *is* the
    /// destination there are no disk writes, and nothing goes to Recently Deleted.
    public nonisolated func replaceFile(_ source: URL, at path: String, expected: PublicFileIdentity,
                                        sourceIdentity: PublicFileIdentity? = nil, moving: Bool = false, consumingCopy owned: PublicFileIdentity? = nil) async throws -> UUID? {
        try await replacePublication(source, at: path, expected: expected, sourceIdentity: sourceIdentity, moving: moving, consumingCopy: owned)?.displacedTrash
    }
    public nonisolated func replacePublication(_ source: URL, at path: String, expected: PublicFileIdentity,
                                               sourceIdentity: PublicFileIdentity? = nil, moving: Bool = false, consumingCopy owned: PublicFileIdentity? = nil) async throws -> PublicPublication? {
        try Self.checkMutable(path)
        let original = try fileURL(path)
        guard let incoming = PublicFileIdentity.read(source), PublicFileIdentity.read(original) == expected,
              sourceIdentity == nil || sourceIdentity == incoming else { throw FMError.conflict }
        if incoming == expected { return nil }
        let a = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        let b = original.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
        guard !a.starts(with: b), !b.starts(with: a) else { throw FMError.invalidPath }
        if let owned, try acceptsDisposableCopy(source, identity: owned, destination: original),
           PublicFileIdentity.read(trashRoot.deletingLastPathComponent())?.device == owned.device {
            return PublicPublication(path: path, identity: owned, displacedTrash: try await publishReplacement(source, sourceID: owned, at: path, expected: expected))
        }
        if moving {
            let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map(Self.fileSystemKey)
            guard a.starts(with: rootParts) else { throw FMError.invalidPath }
            let relative = source.standardizedFileURL.resolvingSymlinksInPath().pathComponents.dropFirst(rootParts.count).joined(separator: "/")
            try Self.checkMutable(relative)
            return PublicPublication(path: path, identity: incoming, displacedTrash: try await publishReplacement(source, sourceID: incoming, at: path, expected: expected))
        }
        let staged = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: staged) }
        let isFolder = Self.isDirectory(source)
        let stamp = isFolder ? nil : try FileSystemSupport.Stamp(source)
        let folderDate = isFolder ? try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate : nil
        try FileManager.default.copyItem(at: source, to: staged)
        try Task.checkCancellation()
        if isFolder { try prepareReplacementArtwork(from: source, staged: staged, to: path) }
        if let stamp, try FileSystemSupport.Stamp(source) != stamp { throw FMError.conflict }
        if isFolder, try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate != folderDate { throw FMError.conflict }
        guard PublicFileIdentity.read(source) == incoming,
              let stagedID = PublicFileIdentity.read(staged) else { throw FMError.conflict }
        return PublicPublication(path: path, identity: stagedID, displacedTrash: try await publishReplacement(staged, sourceID: stagedID, at: path, expected: expected))
    }

    /// Put the complete incoming object in its own *durable* trash container,
    /// then exchange it with the live name. The original is never unlinked or
    /// sent through the purgeable staging directory. A crash on either side
    /// of the exchange leaves both objects recoverable.
    private func publishReplacement(_ incoming: URL, sourceID: PublicFileIdentity,
                                    at path: String, expected: PublicFileIdentity) throws -> UUID {
        try Task.checkCancellation()
        let original = try fileURL(path), fm = FileManager.default
        guard PublicFileIdentity.read(original) == expected, PublicFileIdentity.read(incoming) == sourceID else { throw FMError.conflict }
        try prepareTrash()
        let id = UUID(), container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: false)
        let payload = container.appendingPathComponent(original.lastPathComponent)
        func rename(_ from: URL, _ to: URL, exchange: Bool = false) throws {
            let code = from.withUnsafeFileSystemRepresentation { f in to.withUnsafeFileSystemRepresentation { t -> Int32 in
                guard let f, let t else { return EINVAL }
                return exchange ? fm_file_exchange(f,t) : fm_download_rename_exclusive(f,t)
            } }
            guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
        var exchanged = false
        do {
            try FileSystemSupport.publish(JSONEncoder().encode(TrashRecord(path: path, date: Date())),
                                          to: container.appendingPathComponent(".record"), replacing: false)
            try FileSystemSupport.synchronizeDirectory(container)
            try FileSystemSupport.synchronizeDirectory(trashRoot)
            guard PublicFileIdentity.read(incoming) == sourceID else { throw FMError.conflict }
            try rename(incoming, payload)
            try FileSystemSupport.synchronizeDirectory(container)
            try FileSystemSupport.synchronizeDirectory(incoming.deletingLastPathComponent())
            try Task.checkCancellation()
            guard PublicFileIdentity.read(try fileURL(path)) == expected, PublicFileIdentity.read(payload) == sourceID else { throw FMError.conflict }
            try rename(payload, original, exchange: true)
            exchanged = true
            try FileSystemSupport.synchronizeDirectory(original.deletingLastPathComponent())
            try FileSystemSupport.synchronizeDirectory(container)
            guard PublicFileIdentity.read(payload) == expected, PublicFileIdentity.read(original) == sourceID else { throw FMError.conflict }
            return id
        } catch {
            // Never remove content when the namespace changed unexpectedly or
            // a durability barrier failed. If rollback cannot restore the source
            // without overwriting a new occupant, leave it in Recently Deleted.
            if !exchanged, PublicFileIdentity.read(payload) == sourceID {
                try? rename(payload, incoming)
            }
            if !fm.fileExists(atPath: payload.path) { try? fm.removeItem(at: container) }
            throw error
        }
    }

    /// Publishes bytes as a new file. One write to a protected staging file, then a rename.
    @discardableResult
    public nonisolated func save(_ data: Data, named name: String, in folder: String) async throws -> String {
        try await savePublication(data, named: name, in: folder).path
    }
    public nonisolated func savePublication(_ data: Data, named name: String, in folder: String) async throws -> PublicPublication {
        try PathPolicy.filename(name)
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        try data.write(to: pending, options: [.withoutOverwriting, .completeFileProtection])
        let handle = try FileHandle(forUpdating: pending)
        defer { try? handle.close() }
        try FileSystemSupport.synchronizeCommit(handle)
        try handle.close()
        try Task.checkCancellation()
        return try await publishWitnessed(pending, named: name, in: folder, style: .number)
    }
    /// Moves a finished temporary file into the library without copying its bytes.
    @discardableResult
    public func adopt(_ file: URL, named name: String, in folder: String) throws -> String {
        try adoptPublication(file, named: name, in: folder).path
    }
    public func adoptPublication(_ file: URL, named name: String, in folder: String) throws -> PublicPublication {
        try publishWitnessed(file, named: name, in: folder, style: .number)
    }
    nonisolated static func renameExclusively(_ item: URL, to target: URL) throws {
        let code = item.withUnsafeFileSystemRepresentation { source in target.withUnsafeFileSystemRepresentation { destination -> Int32 in
            guard let source, let destination else { return EINVAL }
            return fm_download_rename_exclusive(source, destination)
        } }
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }
    private func publishWitnessed(_ item: URL, named name: String, in folder: String, style: FileNaming.Style, expectedSource: PublicFileIdentity? = nil) throws -> PublicPublication {
        guard let id = PublicFileIdentity.read(item), expectedSource == nil || expectedSource == id else { throw FMError.conflict }
        let path = try publish(item, named: name, in: folder, style: style, expectedSource: id)
        return PublicPublication(path: path, identity: id)
    }
    /// Moves `item` into `folder` under `name`, or the first free variation of it.
    private func publish(_ item: URL, named name: String, in folder: String, style: FileNaming.Style, expectedSource: PublicFileIdentity? = nil) throws -> String {
        try PathPolicy.filename(name)
        let directory = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        guard Self.isDirectory(directory) else { throw FMError.invalidPath }
        let unique = try FileNaming.unique(name, folder: Self.isDirectory(item), style: style) { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        let originalParent = item.deletingLastPathComponent()
        if let id = expectedSource {
            guard PublicFileIdentity.read(item) == id else { throw FMError.conflict }
            // Unlike Foundation's moveItem a rename never silently starts a
            // cross-volume copy and never overwrites a name claimed meanwhile.
            let target = directory.appendingPathComponent(unique)
            try Self.renameExclusively(item, to: target)
        } else { try FileManager.default.moveItem(at: item, to: directory.appendingPathComponent(unique)) }
        try FileSystemSupport.synchronizeDirectory(directory)
        if originalParent.standardizedFileURL != directory.standardizedFileURL {
            try FileSystemSupport.synchronizeDirectory(originalParent)
        }
        return Self.join(folder, unique)
    }
    @discardableResult
    public func writeText(_ text: String, path: String, expectedDigest: Data? = nil, expectedIdentity: PublicFileIdentity? = nil) throws -> (PublicFileIdentity?, PublicFileIdentity?) {
        try writeText(text, path: path, expectedDigest: expectedDigest, expectedIdentity: expectedIdentity,
                      synchronizingParent: { try FileSystemSupport.synchronizeDirectory($0) })
    }
    func writeText(_ text: String, path: String, expectedDigest: Data? = nil, expectedIdentity: PublicFileIdentity? = nil,
                   synchronizingParent: @Sendable (URL) throws -> Void) throws -> (PublicFileIdentity?, PublicFileIdentity?) {
        try mutable(path)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        let url = try PathPolicy.child(path, of: root), data = Data(text.utf8)
        let stamp = try FileSystemSupport.Stamp(url), before = PublicFileIdentity.read(url)
        guard expectedIdentity == nil || expectedIdentity == before else { throw FMError.conflict }
        let current = try BoundedIO.read(url, limit: 8 * 1_048_576)
        if let expectedDigest, Checksum.sha256(current) != expectedDigest { throw FMError.conflict }
        guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        if current == data { return (before, before) }
        // Preserve the original bytes exactly, even if a future version wrote
        // metadata we cannot decode. An unreadable xattr is not an absent one.
        let annotation = try readMutationAttribute(ItemAttributes.annotation, url.path)
        let created = try url.resourceValues(forKeys: [.creationDateKey]).creationDate
        // Small documents are staged and flushed exactly once, then published
        // only if the original has not changed while the staging write ran.
        var published: PublicFileIdentity?
        try FileSystemSupport.publish(data, to: url, replacing: true, prepare: { staged in
            if let annotation { try ItemAttributes.set(ItemAttributes.annotation, annotation, at: staged.path) }
            if let created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: staged.path) }
            // Capture the actual object after its birth date is fixed. Files can
            // replace the public pathname immediately after the atomic rename.
            guard let id = PublicFileIdentity.read(staged) else { throw CocoaError(.fileReadUnknown) }
            published = id
        }, validate: {
            guard try FileSystemSupport.Stamp(url) == stamp else { throw FMError.conflict }
        })
        try synchronizingParent(url.deletingLastPathComponent())
        return (before, published)
    }
    public func createText(_ text: String, path: String) throws {
        try mutable(path)
        guard text.utf8.count <= 8 * 1_048_576 else { throw FMError.tooLarge }
        let url = try PathPolicy.child(path, of: root)
        try FileSystemSupport.publish(Data(text.utf8), to: url, replacing: false)
        try FileSystemSupport.synchronizeDirectory(url.deletingLastPathComponent())
    }

    // MARK: Changing

    /// Renames in place. A case-only change ("notes" → "Notes") is supported on
    /// case-insensitive volumes. Returns the new path.
    @discardableResult
    public func rename(_ path: String, to name: String, expectedIdentity: PublicFileIdentity? = nil) throws -> String {
        try mutable(path); try PathPolicy.filename(name)
        let fm = FileManager.default
        let source = try PathPolicy.child(path, of: root)
        if let expectedIdentity, PublicFileIdentity.read(source) != expectedIdentity { throw FMError.conflict }
        let newPath = Self.join((path as NSString).deletingLastPathComponent, name)
        guard source.lastPathComponent != name else { return path }
        let destination = source.deletingLastPathComponent().appendingPathComponent(name)
        if fm.fileExists(atPath: destination.path) {
            guard Self.sameItem(source, destination) else { throw FMError.conflict }
            // A case-only change on a case-insensitive volume: one atomic rename, with no
            // temporary name that a crash could leave behind.
            let status = source.withUnsafeFileSystemRepresentation { from in
                destination.withUnsafeFileSystemRepresentation { to in Darwin.rename(from!, to!) }
            }
            guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try FileSystemSupport.synchronizeDirectory(destination.deletingLastPathComponent())
            return newPath
        }
        try fm.moveItem(at: source, to: destination)
        try FileSystemSupport.synchronizeDirectory(destination.deletingLastPathComponent())
        return newPath
    }
    /// Applies many renames, checking every target before changing anything.
    @discardableResult
    public func rename(_ changes: [(path: String, name: String)], identities: [String: PublicFileIdentity] = [:]) throws -> [String] {
        let fm = FileManager.default
        var targets = Set<String>()
        for change in changes {
            try mutable(change.path); try PathPolicy.filename(change.name)
            if let id = identities[change.path], PublicFileIdentity.read(try fileURL(change.path)) != id { throw FMError.conflict }
            let parent = (change.path as NSString).deletingLastPathComponent
            guard targets.insert(FileNaming.key(Self.join(parent, change.name))).inserted else { throw FMError.conflict }
        }
        let renamed = Set(changes.map { FileNaming.key($0.path) })
        for change in changes where change.name != (change.path as NSString).lastPathComponent {
            let parent = (change.path as NSString).deletingLastPathComponent
            let target = Self.join(parent, change.name)
            // A target may only exist if it is the item itself or is being renamed away.
            if fm.fileExists(atPath: try PathPolicy.child(target, of: root).path), FileNaming.key(target) != FileNaming.key(change.path), !renamed.contains(FileNaming.key(target)) {
                throw FMError.conflict
            }
        }
        // Two phases avoid collisions when names are swapped or shifted. The plan is recorded
        // first, so an interruption is finished at the next launch.
        var interim: [(from: URL, to: URL, original: URL)] = []
        var intent = RenameIntent(steps: [])
        for change in changes where change.name != (change.path as NSString).lastPathComponent {
            let parent = (change.path as NSString).deletingLastPathComponent
            intent.steps.append(.init(interim: Self.join(parent, ".fm-rename-" + UUID().uuidString), original: change.path, target: Self.join(parent, change.name)))
        }
        guard !intent.steps.isEmpty else { return changes.map(\.path) }
        try fm.createDirectory(at: renamesRoot, withIntermediateDirectories: true)
        let intentFile = renamesRoot.appendingPathComponent(UUID().uuidString + ".json")
        let encoded = try JSONEncoder().encode(intent)
        guard encoded.count <= 16 * 1_048_576 else { throw FMError.tooLarge }
        try FileSystemSupport.publish(encoded, to: intentFile, replacing: false)
        // The plan must survive a power loss before any original name moves.
        try FileSystemSupport.synchronizeDirectory(renamesRoot)
        let affected = Set(try intent.steps.map { try PathPolicy.child($0.original, of: root).deletingLastPathComponent() })
        var keepIntent = false
        defer {
            if keepIntent { checkedRenames = false }
            else {
                try? fm.removeItem(at: intentFile)
                try? FileSystemSupport.synchronizeDirectory(renamesRoot)
            }
        }
        var stepIndex = 0
        do {
            for change in changes where change.name != (change.path as NSString).lastPathComponent {
                let source = try PathPolicy.child(change.path, of: root)
                let temporary = try PathPolicy.child(intent.steps[stepIndex].interim, of: root); stepIndex += 1
                if let id = identities[change.path], PublicFileIdentity.read(try fileURL(change.path)) != id { throw FMError.conflict }
                try fm.moveItem(at: source, to: temporary)
                interim.append((from: temporary, to: source.deletingLastPathComponent().appendingPathComponent(change.name), original: source))
            }
            for (index, step) in interim.enumerated() {
                do { try fm.moveItem(at: step.from, to: step.to) }
                catch {
                    // Free all occupied destinations before undoing a cycle.
                    for done in interim[..<index].reversed() {
                        do { try fm.moveItem(at: done.to, to: done.from) }
                        catch { keepIntent = true }
                    }
                    throw error
                }
            }
        } catch {
            for step in interim where fm.fileExists(atPath: step.from.path) {
                do { try fm.moveItem(at: step.from, to: step.original) }
                catch { keepIntent = true }
            }
            // Do not retire the durable rename plan until rollback itself is
            // durable. A later prepare can finish any remaining interim name.
            do { for directory in affected { try FileSystemSupport.synchronizeDirectory(directory) } }
            catch { keepIntent = true }
            throw error
        }
        do { for directory in affected { try FileSystemSupport.synchronizeDirectory(directory) } }
        catch { keepIntent = true; throw error }
        return changes.map { Self.join(($0.path as NSString).deletingLastPathComponent, $0.name) }
    }
    /// Moves or copies one item into `folder`, keeping both when a name is taken. Copying into
    /// its own folder produces "Name copy". Copies are made outside the actor (APFS clones
    /// inside the library); a move is a single rename.
    @discardableResult
    public nonisolated func transfer(_ path: String, to folder: String, copy: Bool, expectedIdentity: PublicFileIdentity? = nil) async throws -> String {
        try await transferPublication(path, to: folder, copy: copy, expectedIdentity: expectedIdentity).path
    }
    public nonisolated func transferPublication(_ path: String, to folder: String, copy: Bool, named desired: String? = nil, expectedIdentity: PublicFileIdentity? = nil) async throws -> PublicPublication {
        if let desired { guard !copy else { throw FMError.invalidPath }; try PathPolicy.filename(desired) }
        let target = folder.isEmpty ? root : try PathPolicy.child(folder, of: root)
        guard Self.isDirectory(target) else { throw FMError.invalidPath }
        if copy { try PathPolicy.validate(path) } else { try Self.checkMutable(path) }
        let source = try PathPolicy.child(path, of: root)
        guard let initial = PublicFileIdentity.read(source), expectedIdentity == nil || expectedIdentity == initial else { throw FMError.conflict }
        // Compared without case: APFS volumes on iPad are case-insensitive.
        let lowerFolder = folder.lowercased(), lowerPath = path.lowercased()
        guard lowerFolder != lowerPath, !lowerFolder.hasPrefix(lowerPath + "/") else { throw FMError.unsupported("A folder cannot be placed inside itself.") }
        let parent = Self.parent(of: path)
        if !copy {
            let wanted = desired ?? source.lastPathComponent
            if parent == folder, wanted == source.lastPathComponent { return PublicPublication(path: path, identity: initial) }
            return try await publishWitnessed(source, named: wanted, in: folder, style: .number, expectedSource: initial)
        }
        if Self.isDirectory(source) {
            let results = try await copyArtworkPublications([(path, folder)], expected: [path: initial])
            guard let result = results.first else { throw FMError.invalidData }
            return result
        }
        let pending = try StagingArea.freshURL()
        defer { try? FileManager.default.removeItem(at: pending) }
        let before = try FileSystemSupport.Stamp(source)
        try FileManager.default.copyItem(at: source, to: pending)
        guard PublicFileIdentity.read(source) == initial, try FileSystemSupport.Stamp(source) == before else { throw FMError.conflict }
        try Task.checkCancellation()
        return try await publishWitnessed(pending, named: source.lastPathComponent, in: folder, style: parent == folder ? .copy : .number)
    }
    /// Moves or copies items; items inside another listed folder travel with it.
    @discardableResult
    public nonisolated func transfer(_ paths: [String], to folder: String, copy: Bool) async throws -> [String] {
        let roots = Self.topLevel(paths)
        if copy, roots.count > 1, try roots.contains(where: { Self.isDirectory(try fileURL($0)) }) {
            return try await copyWithArtwork(roots.map { ($0, folder) })
        }
        var results: [String] = []
        for path in roots {
            try Task.checkCancellation()
            results.append(try await transfer(path, to: folder, copy: copy))
        }
        return results
    }
    @discardableResult
    public nonisolated func duplicate(_ paths: [String]) async throws -> [String] {
        let roots = Self.topLevel(paths)
        if roots.count > 1, try roots.contains(where: { Self.isDirectory(try fileURL($0)) }) {
            return try await copyWithArtwork(roots.map { ($0, Self.parent(of: $0)) })
        }
        var results: [String] = []
        for path in roots { results.append(try await transfer(path, to: Self.parent(of: path), copy: true)) }
        return results
    }
    /// Permanently removes items. The app normally uses Recently Deleted instead.
    public nonisolated func delete(_ paths: [String]) async throws {
        for path in Self.topLevel(paths) {
            try Task.checkCancellation()
            try Self.checkMutable(path)
            try await discard(PathPolicy.child(path, of: root))
        }
    }
    /// Zips the items into a new archive in `folder`. A single folder is zipped as itself;
    /// several items share a folder named after the archive. Zipping runs outside the actor.
    @discardableResult
    public nonisolated func compress(_ paths: [String], in folder: String, name: String) async throws -> String {
        try await compressPublication(paths, in: folder, name: name).path
    }
    public nonisolated func compressPublication(_ paths: [String], in folder: String, name: String) async throws -> PublicPublication {
        let fm = FileManager.default
        let sources = try Self.topLevel(paths).map { try PathPolicy.child($0, of: root) }
        guard !sources.isEmpty else { throw FMError.invalidPath }
        try PathPolicy.filename(name)
        let staging = try StagingArea.freshURL()
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? fm.removeItem(at: staging) }
        let container: URL
        if sources.count == 1, Self.isDirectory(sources[0]) { container = sources[0] }
        else {
            let stem = (name as NSString).deletingPathExtension
            container = staging.appendingPathComponent(stem.isEmpty ? "Archive" : stem, isDirectory: true)
            try fm.createDirectory(at: container, withIntermediateDirectories: false)
            // APFS clones these copies, so staging costs no extra space.
            for source in sources { try Task.checkCancellation(); try fm.copyItem(at: source, to: container.appendingPathComponent(source.lastPathComponent)) }
        }
        let output = try Self.zip(container, into: staging)
        try Task.checkCancellation()
        return try await publishWitnessed(output, named: name, in: folder, style: .number)
    }
    /// Zips a folder (and its contents) into a new file inside `staging`.
    public static func zip(_ directory: URL, into staging: URL) throws -> URL {
        let output = staging.appendingPathComponent(UUID().uuidString + ".zip")
        var coordination: NSError?, failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: [.forUploading], error: &coordination) { zip in
            do { try FileManager.default.moveItem(at: zip, to: output) }
            catch { do { try FileManager.default.copyItem(at: zip, to: output) } catch { failure = error } }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
        return output
    }

    // MARK: Metadata

    /// The thumbnail choice kept with a video file (for entries made outside a listing).
    public nonisolated static func thumbnail(at url: URL) -> ThumbnailChoice? {
        ItemAttributes.thumbnail(at: url.path, video: FileKind(extension: url.pathExtension) == .video, image: FileKind(extension: url.pathExtension) == .image)
    }
    /// Stores the video's thumbnail choice with the file (nil: automatic).
    public nonisolated func setThumbnail(_ path: String, choice: ThumbnailChoice?, expectedIdentity: PublicFileIdentity? = nil) throws {
        let url = try PathPolicy.child(path, of: root)
        if let choice { guard choice.valid else { throw FMError.invalidData } }
        guard let identity = PublicFileIdentity.read(url), expectedIdentity == nil || expectedIdentity == identity else { throw FMError.conflict }
        let existing = try readMutationAttribute(ItemAttributes.thumbnail, url.path)
        let legacy = try readMutationAttribute(ItemAttributes.poster, url.path)
        let next = choice?.encoded()
        let samePresentation: Bool
        if let choice, let existing, let old = ThumbnailChoice(encoded: existing) { samePresentation = old.samePresentation(as: choice) }
        else { samePresentation = false }
        let changeChoice = !samePresentation && existing != next
        guard changeChoice || legacy != nil else { return }
        guard PublicFileIdentity.read(url) == identity else { throw FMError.conflict }
        if changeChoice { try ItemAttributes.set(ItemAttributes.thumbnail, next, at: url.path) }
        if legacy != nil { try ItemAttributes.set(ItemAttributes.poster, nil, at: url.path) }
        try FileSystemSupport.synchronizeItemMetadata(url)
    }

    public nonisolated static func annotation(at url: URL) -> ItemAnnotation? {
        ItemAttributes.annotation(at: url.path)
    }
    /// One nonrepetitive metadata write, attached to the item so moves and renames
    /// are handled by the filesystem. Never replace unreadable existing metadata.
    public func updateAnnotation(_ path: String, patch: ItemAnnotationPatch, expectedIdentity: PublicFileIdentity? = nil) throws {
        _ = try mutateAnnotation(path, expectedIdentity: expectedIdentity) { patch.applying(to: $0) }
    }
    public func setAnnotation(_ path: String, value: ItemAnnotation?, expectedIdentity: PublicFileIdentity? = nil) throws {
        _ = try mutateAnnotation(path, expectedIdentity: expectedIdentity) { _ in value }
    }
    /// One authoritative, throwing read per edit. A patch never merges into a
    /// fabricated empty annotation; unrelated notes, loops and artwork survive.
    @discardableResult
    private func mutateAnnotation(_ path: String, expectedIdentity: PublicFileIdentity?,
                                  _ transform: (ItemAnnotation?) -> ItemAnnotation?) throws -> Bool {
        let url = try PathPolicy.child(path, of: root)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        guard values.isDirectory == true || values.isRegularFile == true,
              let identity = PublicFileIdentity.read(url), expectedIdentity == nil || expectedIdentity == identity else { throw FMError.conflict }
        let kind: FileKind = values.isDirectory == true ? .folder : FileKind(extension: url.pathExtension)
        let prior = try readMutationAttribute(ItemAttributes.annotation, url.path).map { try ItemAnnotation.decode($0, privateMode: false) }
        let next = transform(prior).flatMap { $0.isEmpty ? nil : $0 }
        guard prior != next else { return false }
        let data = try next?.encoded(privateMode: false, kind: kind)
        guard PublicFileIdentity.read(url) == identity else { throw FMError.conflict }
        try ItemAttributes.set(ItemAttributes.annotation, data, at: url.path)
        try FileSystemSupport.synchronizeItemMetadata(url)
        return true
    }

    /// Compare and merge the old cover in the same actor step; do not replace
    /// unrelated metadata or a newer, deliberately chosen picture.
    @discardableResult
    public func repairFolderArtwork(_ path: String, expectedIdentity: PublicFileIdentity,
                                    prior: AlbumCover, replacement: AlbumCover) throws -> Bool {
        let url = try PathPolicy.child(path, of: root)
        guard prior != replacement, PublicFileIdentity.read(url) == expectedIdentity, Self.isDirectory(url) else { return false }
        return try mutateAnnotation(path, expectedIdentity: expectedIdentity) { old in
            guard var note = old, note.folderArtwork == prior else { return old }
            note.folderArtwork = replacement
            return note
        }
    }

    // MARK: Recently Deleted

    /// Before permanently emptying a known trash container, match only
    /// album references against the actual payload's identity, even after an
    /// external move. No media bytes are read; unrelated replacement files survive.
    private nonisolated func albumSources(inTrash ids: [UUID], albums: [FileAlbum]) throws -> [UUID: Set<PlaylistReference>] {
        guard !ids.isEmpty, !albums.isEmpty else { return [:] }
        var byInode: [UInt64: [PlaylistReference]] = [:], legacy = Set<String>()
        for album in albums {
            try Task.checkCancellation()
            album.forEachSource { ref in
                if let id = ref.identity { byInode[id.inode, default: []].append(ref) }
                else if let path = ref.path { legacy.insert(path) }
            }
        }
        guard !byInode.isEmpty || !legacy.isEmpty else { return [:] }
        var removed: [UUID: Set<PlaylistReference>] = [:]
        let fm = FileManager.default
        for id in Set(ids) {
            try Task.checkCancellation()
            guard let trash = try? trashEntry(id) else { continue }
            func witness(_ url: URL, _ oldPath: String, attributes: [FileAttributeKey: Any]) {
                if let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                   let candidates = byInode[inode], let actual = PublicFileIdentity.read(url) {
                    // Match the object, not the possibly obsolete stored path:
                    // Finder can move it and the user can trash it before opening the album.
                    for ref in candidates where ref.identity == actual { removed[id, default: []].insert(ref) }
                }
                if legacy.contains(oldPath), let live = try? fileURL(oldPath), !fm.fileExists(atPath: live.path) {
                    removed[id, default: []].insert(PlaylistReference(path: oldPath))
                }
            }
            let attrs = (try? fm.attributesOfItem(atPath: trash.payload.path)) ?? [:]
            witness(trash.payload, trash.entry.originalPath, attributes: attrs)
            guard attrs[.type] as? FileAttributeType == .typeDirectory,
                  let walk = fm.enumerator(atPath: trash.payload.path) else { continue }
            var visited = 0
            for case let relative as String in walk {
                visited += 1; if visited & 255 == 0 { try Task.checkCancellation() }
                let attrs = walk.fileAttributes ?? [:]
                guard attrs[.type] as? FileAttributeType != .typeSymbolicLink,
                      !(relative as NSString).lastPathComponent.hasPrefix(".") else { walk.skipDescendants(); continue }
                let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
                guard inode.map({ byInode[$0] != nil }) == true || !legacy.isEmpty else { continue }
                witness(trash.payload.appendingPathComponent(relative), Self.join(trash.entry.originalPath, relative), attributes: attrs)
            }
        }
        return removed
    }

    /// Moves items into Recently Deleted. Each one keeps its name, metadata and origin.
    /// Returns the Recently Deleted identifiers, for Undo.
    @discardableResult
    public func moveToTrash(_ paths: [String], expected: [String: PublicFileRevision] = [:],
                            keeping: [String: (path: String, revision: PublicFileRevision)] = [:], identities: [String: PublicFileIdentity] = [:]) throws -> [UUID] {
        let fm = FileManager.default
        let requested = keeping.isEmpty ? Set<String>() : Set(paths.map(Self.fileSystemKey))
        try prepareTrash()
        var ids: [UUID] = []
        for path in Self.topLevel(paths) {
            try Task.checkCancellation()
            try mutable(path)
            let source = try PathPolicy.child(path, of: root)
            guard fm.fileExists(atPath: source.path) else { throw FMError.invalidPath }
            let retained = try keeping[path].map { keeper -> (URL, PublicFileRevision) in
                var parent = keeper.path
                while !parent.isEmpty {
                    guard !requested.contains(Self.fileSystemKey(parent)) else { throw FMError.conflict }
                    parent = Self.parent(of: parent)
                }
                return (try PathPolicy.child(keeper.path, of: root), keeper.revision)
            }
            func verifyCopies() throws {
                if let id = identities[path], PublicFileIdentity.read(source) != id { throw FMError.conflict }
                if let revision = expected[path], !revision.matches(source) { throw FMError.conflict }
                if let (url, revision) = retained, !revision.matches(url) { throw FMError.conflict }
            }
            try verifyCopies()
            let id = UUID()
            let container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
            try fm.createDirectory(at: container, withIntermediateDirectories: false)
            let payload = container.appendingPathComponent(source.lastPathComponent)
            do {
                let bytes = try JSONEncoder().encode(TrashRecord(path: path, date: Date()))
                try FileSystemSupport.publish(bytes, to: container.appendingPathComponent(".record"), replacing: false)
                try FileSystemSupport.synchronizeDirectory(container)
                try FileSystemSupport.synchronizeDirectory(trashRoot)
                // Files and a connected computer can edit Public outside this actor.
                // Recheck both path revisions immediately before moving the selected file.
                try verifyCopies()
                try fm.moveItem(at: source, to: payload)
                try FileSystemSupport.synchronizeDirectory(container)
                try FileSystemSupport.synchronizeDirectory(source.deletingLastPathComponent())
            } catch {
                // After a rename (or an uncertain rename failure), the trash
                // container may be the sole copy. Never clean it up as a failed draft.
                if !fm.fileExists(atPath: payload.path), fm.fileExists(atPath: source.path) {
                    try? fm.removeItem(at: container)
                }
                throw error
            }
            ids.append(id)
        }
        return ids
    }
    public nonisolated func trashedItems() async throws -> [TrashedEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashRoot.path) else { return [] }
        try checkTrashRoot()
        var result: [TrashedEntry] = []
        for name in try fm.contentsOfDirectory(atPath: trashRoot.path) {
            guard let id = UUID(uuidString: name), let entry = try? trashEntry(id) else { continue }
            result.append(entry.entry)
        }
        return result.sorted { $0.date > $1.date }
    }
    /// How many items wait in Recently Deleted: one directory listing, no records read.
    public nonisolated func trashedCount() async -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: trashRoot.path)) ?? []
        return names.reduce(0) { UUID(uuidString: $1) == nil ? $0 : $0 + 1 }
    }
    /// The URL of a deleted item, for previewing it before restoring.
    public nonisolated func trashedURL(_ id: UUID) throws -> URL { try trashEntry(id).payload }
    /// Restores items to their folder, or the top level when that folder is gone.
    @discardableResult
    public func restoreFromTrash(_ ids: [UUID]) throws -> [String] {
        try ids.map { try restorePublication($0).path }
    }
    /// Bind Undo to the payload still inside Recently Deleted, never to an inode
    /// statted at its public name after returning to a reentrant UI task.
    public func restorePublication(_ id: UUID) throws -> PublicPublication {
        try Task.checkCancellation()
        let (entry, payload) = try trashEntry(id)
        var folder = Self.parent(of: entry.originalPath)
        if !folder.isEmpty {
            let original = try? PathPolicy.child(folder, of: root)
            if original.map(Self.isDirectory) != true { folder = "" }
        }
        let published = try publishWitnessed(payload, named: entry.name, in: folder, style: .number)
        try? FileManager.default.removeItem(at: payload.deletingLastPathComponent())
        try FileSystemSupport.synchronizeDirectory(trashRoot)
        return published
    }
    /// Deletes items for good. Each one leaves Recently Deleted at once (a rename); the data
    /// is removed afterwards outside the actor.
    public typealias AlbumPurge = @Sendable (Set<PlaylistReference>) async -> Void
    public nonisolated func deletePermanently(trashed ids: [UUID], albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws {
        let witnessed = try albumSources(inTrash: ids, albums: albums)
        var removed = Set<PlaylistReference>()
        do {
            for id in ids {
                try Task.checkCancellation()
                let container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
                guard Self.isDirectory(container) else { continue }
                try await discard(container)
                if let refs = witnessed[id] { removed.formUnion(refs) }
            }
        } catch {
            if !removed.isEmpty { await didPurge?(removed) }
            throw error
        }
        if !removed.isEmpty { await didPurge?(removed) }
    }
    public nonisolated func emptyTrash(albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws {
        guard FileManager.default.fileExists(atPath: trashRoot.path) else { return }
        try checkTrashRoot()
        try await deletePermanently(trashed: try FileManager.default.contentsOfDirectory(atPath: trashRoot.path).compactMap(UUID.init(uuidString:)), albums: albums, didPurge: didPurge)
    }
    /// Removes items deleted before `date`, and incomplete entries left by an interruption.
    @discardableResult
    public nonisolated func purgeTrash(olderThan date: Date, albums: [FileAlbum] = [], didPurge: AlbumPurge? = nil) async throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashRoot.path) else { return 0 }
        try checkTrashRoot()
        var expired: [UUID] = []
        for name in try fm.contentsOfDirectory(atPath: trashRoot.path) {
            guard let id = UUID(uuidString: name) else { continue }
            if let entry = try? trashEntry(id) { if entry.entry.date < date { expired.append(id) } }
            else {
                // Only an entry left empty by an interruption is removed early; one whose item
                // cannot be told apart is kept rather than risk deleting a file.
                let container = trashRoot.appendingPathComponent(name)
                guard let contents = try? fm.contentsOfDirectory(atPath: container.path),
                      contents.allSatisfy({ $0 == ".record" }),
                      let created = try? container.resourceValues(forKeys: [.creationDateKey]).creationDate,
                      created < Date().addingTimeInterval(-86_400) else { continue }
                expired.append(id)
            }
        }
        try await deletePermanently(trashed: expired, albums: albums, didPurge: didPurge)
        return expired.count
    }
    /// Takes an item out of view with one rename into the staging area (wiped at launch, so an
    /// interruption still finishes the job), then deletes it there off the actor.
    private nonisolated func discard(_ url: URL) async throws {
        let doomed = try StagingArea.freshURL()
        try await moveAside(url, to: doomed)
        try? FileManager.default.removeItem(at: doomed)
    }
    private func moveAside(_ url: URL, to doomed: URL) throws {
        try FileManager.default.moveItem(at: url, to: doomed)
    }
    private nonisolated func trashEntry(_ id: UUID) throws -> (entry: TrashedEntry, payload: URL) {
        let fm = FileManager.default
        let container = trashRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let flags = try container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidData }
        let names = try fm.contentsOfDirectory(atPath: container.path).filter { $0 != ".record" }
        // The item is the one entry that is not ours; hidden files another app adds are ignored.
        let visible = names.filter { !$0.hasPrefix(".") }
        guard let name = visible.count == 1 ? visible.first : (names.count == 1 ? names.first : nil) else { throw FMError.invalidData }
        try PathPolicy.filename(name)
        // A damaged or missing record still leaves a restorable item: it goes back to the
        // top level and is dated by its folder.
        let stored = try? JSONDecoder().decode(TrashRecord.self, from: BoundedIO.read(container.appendingPathComponent(".record"), limit: 64 * 1024))
        let record = stored.flatMap { (try? PathPolicy.validate($0.path)) != nil ? $0 : nil }
            ?? TrashRecord(path: name, date: (try? container.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
        let payload = container.appendingPathComponent(name)
        let values = try payload.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true else { throw FMError.invalidData }
        let folder = values.isDirectory == true
        return (TrashedEntry(id: id, name: name, originalPath: record.path, date: record.date, folder: folder, size: folder ? 0 : Int64(values.fileSize ?? 0)), payload)
    }
    private func prepareTrash() throws {
        try FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        try checkTrashRoot()
    }
    private nonisolated func checkTrashRoot() throws {
        let flags = try trashRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
    }

    // MARK: Helpers

    private func mutable(_ path: String) throws { try Self.checkMutable(path) }
    private static func checkMutable(_ path: String) throws {
        try PathPolicy.validate(path)
        guard !isAnchor(path) else { throw FMError.unsupported("This standard folder stays in place.") }
    }
    public static func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    /// The folder part of a library-relative path ("" at the top level).
    public static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
    static func isAnchor(_ name: String) -> Bool { FolderSequence.anchors.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
    /// Distinct paths that are not inside another listed path, in their original order.
    /// A path is dropped when any prefix ending just before one of its "/" is listed, which is
    /// the same rule as `hasPrefix(other + "/")` but linear in the total path length.
    public static func topLevel(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        return unique.filter { path in
            var cursor = path.endIndex
            while let slash = path[..<cursor].lastIndex(of: "/") {
                if seen.contains(String(path[..<slash])) { return false }
                cursor = slash
            }
            return true
        }
    }
    static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
    static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
    private final class ChildCounts: @unchecked Sendable {
        let values = NSCache<NSString, NSNumber>()
        init() { values.countLimit = 2_048 }
    }
    private static let childCounts = ChildCounts()
    static func visibleChildren(_ url: URL, identity: PublicFileIdentity? = nil, modified: Date? = nil) -> Int? {
        let key: NSString? = identity.flatMap { identity in
            modified.map { "\(identity.device):\(identity.inode):\(identity.created.timeIntervalSinceReferenceDate):\($0.timeIntervalSinceReferenceDate)" as NSString }
        }
        if let key, let cached = childCounts.values.object(forKey: key) { return cached.intValue }
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return nil }
        let count = children.lazy.filter { !$0.hasPrefix(".") }.count
        if let key { childCounts.values.setObject(NSNumber(value: count), forKey: key) }
        return count
    }
    private static func sameItem(_ first: URL, _ second: URL) -> Bool {
        var a = stat(), b = stat()
        guard first.path.withCString({ lstat($0, &a) }) == 0, second.path.withCString({ lstat($0, &b) }) == 0 else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }
}
