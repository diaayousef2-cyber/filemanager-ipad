import Foundation
import CGuard

/// The public library: ordinary files directly in the app's Documents folder, visible in the
/// Files app and to a computer (Finder or iTunes file sharing), and editable there while the
/// app runs. Nothing else lives in Documents: Recently Deleted and rename records are kept in
/// Application Support.
///
/// Reads never wait for the actor, so listing, searching and Get Info stay instant while a long
/// copy runs. The actor only serializes the short steps that pick a name and publish an item,
/// so two operations can never choose the same name; copying, zipping and deleting large trees
/// happen outside it.
///
/// By topic: `+Reading`, `+Creating`, `+Changing`, `+Trash`, `+Metadata`, `+CopyArtwork`,
/// `PublicDownloadPublication`, `PublicDuplicateCleanup`.
public actor PublicStore {
    public nonisolated let root: URL
    /// Recently Deleted lives beside the library so it never appears inside it.
    public let trashRoot: URL
    private var checkedRenames = false
    nonisolated var renamesRoot: URL { trashRoot.deletingLastPathComponent().appendingPathComponent("Renames", isDirectory: true) }
    // Display reads are deliberately forgiving; a mutation must distinguish a
    // missing xattr from an I/O failure. The injectable reader is used only
    // for explicit edits, never for hot directory listings or previews.
    nonisolated let readMutationAttribute: @Sendable (String, String) throws -> Data?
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
    /// A batch rename could not be settled: the next `prepare` finishes it.
    func recheckRenames() { checkedRenames = false }
    /// The library folder and the standard folders exist (recreated when removed elsewhere).
    nonisolated func ensureLibrary() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try FileSystemSupport.requireDirectory(root)
        for name in FolderSequence.anchors {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                try FileSystemSupport.requireDirectory(url)
            } else { try? fm.createDirectory(at: url, withIntermediateDirectories: false) }
        }
    }

    // MARK: Publishing

    /// Moves `item` into `folder` under `name`, or the first free variation of it, in one exclusive
    /// rename: never a silent copy between volumes, never over a name claimed meanwhile. The returned
    /// identity is the object that was moved, whatever takes its name later.
    func publishWitnessed(_ item: URL, named name: String, in folder: String, style: FileNaming.Style, expectedSource: PublicFileIdentity? = nil) throws -> PublicPublication {
        guard let id = PublicFileIdentity.read(item), expectedSource == nil || expectedSource == id else { throw FMError.conflict }
        try PathPolicy.filename(name)
        let directory = folder.isEmpty ? root : try PathPolicy.child(folder, of: root), isFolder = Self.isDirectory(item)
        guard Self.isDirectory(directory) else { throw FMError.invalidPath }
        let parent = item.deletingLastPathComponent()
        // The Files app or a computer can take the chosen name in between: choose again.
        for attempt in 0..<9 {
            let free = try FileNaming.unique(name, folder: isFolder, style: style) { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
            do { try FileSystemSupport.renameExclusively(item, to: directory.appendingPathComponent(free)) }
            catch FMError.nameTaken where attempt < 8 { continue }
            try FileSystemSupport.synchronizeDirectory(directory)
            if parent.standardizedFileURL != directory.standardizedFileURL { try FileSystemSupport.synchronizeDirectory(parent) }
            return PublicPublication(path: Self.join(folder, free), identity: id)
        }
        throw FMError.nameTaken
    }

    // MARK: Helpers

    /// Resolves a library path to a file URL. It reads no actor state, so opening a
    /// file never waits for a long copy or import to finish.
    public nonisolated func fileURL(_ path: String) throws -> URL { try PathPolicy.child(path, of: root) }
    nonisolated func folderURL(_ path: String) throws -> URL { path.isEmpty ? root : try PathPolicy.child(path, of: root) }
    static func checkMutable(_ path: String) throws {
        try PathPolicy.validate(path)
        guard !isAnchor(path) else { throw FMError.unsupported("This standard folder stays in place.") }
    }
    public static func join(_ folder: String, _ name: String) -> String { PublicPath.join(folder, name) }
    /// The folder part of a library-relative path ("" at the top level).
    public static func parent(of path: String) -> String { PublicPath.parent(of: path) }
    /// How APFS on iPad compares names: without case, with Unicode normalization.
    static func fileSystemKey(_ name: String) -> String { PublicPath.key(name) }
    /// Distinct paths that are not inside another listed path, in their original order.
    public static func topLevel(_ paths: [String]) -> [String] { PublicPath.topLevel(paths) }
    static func isAnchor(_ name: String) -> Bool { FolderSequence.anchors.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
    static func isDirectory(_ url: URL) -> Bool { (try? FileSystemSupport.requireDirectory(url)) != nil }
    static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
}
