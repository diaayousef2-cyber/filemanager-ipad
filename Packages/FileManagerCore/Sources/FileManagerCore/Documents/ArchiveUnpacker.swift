import Foundation

/// What an archive holds under one name.
public struct ArchiveMember: Sendable, Equatable {
    public let path: String
    /// Nil: a single packed file, whose size only shows when it is unpacked.
    public let size: Int64?
    public let folder: Bool
    public var name: String { (path as NSString).lastPathComponent }
    public init(path: String, size: Int64?, folder: Bool) { self.path = path; self.size = size; self.folder = folder }
}

/// An entry as the reader of an archive meets it.
public struct ArchiveItem: Sendable {
    public var path: String
    public var size: Int64?
    public var folder: Bool
    /// An ordinary file or folder, no link or device.
    public var ordinary: Bool
    public var encrypted: Bool
    public var modified: Date?
    public init(path: String, size: Int64?, folder: Bool, ordinary: Bool, encrypted: Bool = false, modified: Date? = nil) {
        self.path = path; self.size = size; self.folder = folder; self.ordinary = ordinary; self.encrypted = encrypted; self.modified = modified
    }
}

/// Takes the entries of an archive one after another, whichever library reads it, and writes them by the app's own
/// rules for names: nothing leaves the folder, links are left out, nothing is overwritten.
public final class ArchiveUnpacker {
    public static let maximumMembers = 200_000
    public private(set) var members: [ArchiveMember] = []
    /// Links, which are left out.
    public private(set) var skipped: [String] = []
    private let output: URL?
    private let progress: ((Int64) -> Void)?
    private var names = Set<String>(), expanded: Int64 = 0, total: Int64 = 0
    private var open: (handle: FileHandle, target: URL, item: ArchiveItem, written: Int64)?

    /// - Parameters:
    ///   - output: an empty folder; nil only lists.
    ///   - progress: hears of the bytes written.
    public init(output: URL?, progress: ((Int64) -> Void)? = nil) { self.output = output; self.progress = progress }
    deinit { try? open?.handle.close() }

    /// What a Mac packs beside the files for itself.
    public static func isLeftover(_ path: String) -> Bool { path == "__MACOSX" || path.hasPrefix("__MACOSX/") || path.hasSuffix(".DS_Store") }

    /// True: its contents are wanted; `write` and then `finish` follow.
    public func begin(_ item: ArchiveItem) throws -> Bool {
        try Task.checkCancellation()
        guard !item.encrypted else { throw Self.protected }
        // "./folder/file" is how tar often names things.
        var path = item.path.split(separator: "/", omittingEmptySubsequences: false).drop { $0 == "." }.joined(separator: "/")
        if item.folder { while path.hasSuffix("/") { path.removeLast() } }
        if path.isEmpty ? item.folder : Self.isLeftover(path) { return false }
        // Names from other systems get the nearest one allowed here; a path that leads out of the folder is refused.
        path = path.split(separator: "/", omittingEmptySubsequences: false).map { ["", ".", ".."].contains($0) ? String($0) : FileNaming.accepted(String($0)) }.joined(separator: "/")
        try PathPolicy.validate(path)
        guard members.count < Self.maximumMembers else { throw FMError.tooLarge }
        guard item.ordinary else { skipped.append(path); return false }
        if item.folder {
            // A folder may be listed again and again.
            if names.insert(FileNaming.key(path)).inserted { members.append(ArchiveMember(path: path, size: 0, folder: true)) }
            if let output { try FileManager.default.createDirectory(at: PathPolicy.child(path, of: output), withIntermediateDirectories: true) }
            return false
        }
        // Two names that differ only in their capitals are one name here: both files are kept.
        if !names.insert(FileNaming.key(path)).inserted {
            let folder = PublicPath.parent(of: path)
            let free = try FileNaming.unique((path as NSString).lastPathComponent, folder: false) { names.contains(FileNaming.key(PublicPath.join(folder, $0))) }
            path = PublicPath.join(folder, free); names.insert(FileNaming.key(path))
        }
        if let size = item.size {
            guard size >= 0, size <= 1 << 40 else { throw FMError.tooLarge }
            expanded += size
            guard expanded <= 1 << 41 else { throw FMError.tooLarge }
        }
        members.append(ArchiveMember(path: path, size: item.size, folder: false))
        guard let output else { return false }
        let target = try PathPolicy.child(path, of: output)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: target, options: [.withoutOverwriting, .completeFileProtection])
        open = (try FileHandle(forWritingTo: target), target, item, 0)
        return true
    }
    /// The next piece of the entry. Pieces come in order; what is left out between them is zeros.
    public func write(_ data: Data, at offset: Int64) throws {
        try Task.checkCancellation()
        let length = Int64(data.count)
        guard let entry = open, offset >= entry.written, offset <= entry.item.size ?? 1 << 40, length <= (entry.item.size ?? 1 << 40) - offset else { throw FMError.invalidData }
        try entry.handle.seek(toOffset: UInt64(offset)); try entry.handle.write(contentsOf: data)
        open?.written = offset + length; total += length
        progress?(total)
    }
    /// The entry has ended.
    public func finish() throws {
        guard let entry = open else { throw FMError.invalidData }
        open = nil
        do { try entry.handle.truncate(atOffset: UInt64(entry.item.size ?? entry.written)) } catch { try? entry.handle.close(); throw error }
        try entry.handle.close()
        // The file is as old as it was when it was packed.
        if let date = entry.item.modified { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: entry.target.path) }
    }

    static let protected = FMError.unsupported("This archive is protected by a password, which the app cannot open.")
}

/// The kinds of archive the app makes. The name decides.
public enum ArchiveFormat: CaseIterable, Sendable {
    case zip, tar, tarGzip, sevenZip
    private var endings: [String] {
        switch self {
        case .zip: [".zip"]
        case .tar: [".tar"]
        case .tarGzip: [".tar.gz", ".tgz"]
        case .sevenZip: [".7z"]
        }
    }
    public init?(name: String) {
        let name = name.lowercased()
        guard let kind = Self.allCases.first(where: { $0.endings.contains(where: name.hasSuffix) }) else { return nil }
        self = kind
    }
    /// The name without what says how it is packed: "Trip.tar.xz" is "Trip".
    public static func stem(of name: String) -> String {
        let once = (name as NSString).deletingPathExtension
        return once.lowercased().hasSuffix(".tar") ? (once as NSString).deletingPathExtension : once
    }
}
