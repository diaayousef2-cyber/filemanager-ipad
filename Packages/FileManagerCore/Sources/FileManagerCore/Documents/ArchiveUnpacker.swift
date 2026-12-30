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
    /// While saving what can be read of a damaged archive: what is missing, or there only in part.
    public private(set) var damaged: [String] = []
    /// The archive ends before its end, or something in it could not be read.
    public private(set) var broken = false
    private let output: URL?
    private let progress: ((Int64) -> Void)?
    private let expansionLimit: Int64
    private var names = Set<String>(), expanded: Int64 = 0, total: Int64 = 0
    private var headers = 0
    private var open: (handle: FileHandle, target: URL, item: ArchiveItem, written: Int64)?

    /// - Parameters:
    ///   - output: an empty folder; nil only lists.
    ///   - progress: hears of the bytes written.
    public convenience init(output: URL?, progress: ((Int64) -> Void)? = nil) {
        self.init(output: output, expansionLimit: 1 << 41, progress: progress)
    }
    init(output: URL?, expansionLimit: Int64, progress: ((Int64) -> Void)? = nil) {
        self.output = output; self.expansionLimit = max(0, expansionLimit); self.progress = progress
    }
    deinit { try? open?.handle.close() }

    /// What a Mac packs beside the files for itself.
    public static func isLeftover(_ path: String) -> Bool { path == "__MACOSX" || path.hasPrefix("__MACOSX/") || path == ".DS_Store" || path.hasSuffix("/.DS_Store") }

    /// True: its contents are wanted; `write` and then `finish` follow.
    public func begin(_ item: ArchiveItem) throws -> Bool {
        try Task.checkCancellation()
        guard open == nil else { throw FMError.invalidData }
        guard headers < Self.maximumMembers else { throw FMError.tooLarge }
        headers += 1 // Skipped links, directory repeats and sidecars are headers too.
        guard !item.encrypted else { throw Self.protected }
        // "./folder/file" is how tar often names things.
        var path = item.path.split(separator: "/", omittingEmptySubsequences: false).drop { $0 == "." }.joined(separator: "/")
        if item.folder { while path.hasSuffix("/") { path.removeLast() } }
        if path.isEmpty ? item.folder : Self.isLeftover(path) { return false }
        // Names from other systems get the nearest one allowed here; a path that leads out of the folder is refused.
        path = path.split(separator: "/", omittingEmptySubsequences: false).map { ["", ".", ".."].contains($0) ? String($0) : FileNaming.accepted(String($0)) }.joined(separator: "/")
        try PathPolicy.validate(path)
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
            guard size >= 0, size <= 1 << 40, size <= expansionLimit - expanded else { throw FMError.tooLarge }
            expanded += size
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
        // Some streams have no length in their headers. Their logical growth, including
        // sparse gaps, shares the same archive-wide allowance as sizes known at begin.
        let end = offset + length, extra = entry.item.size == nil ? end - entry.written : 0
        guard extra <= expansionLimit - expanded else { throw FMError.tooLarge }
        try entry.handle.seek(toOffset: UInt64(offset)); try entry.handle.write(contentsOf: data)
        open?.written = end; expanded += extra; total += length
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

    /// Reading failed, in the entry that is open or between two. What came out of a file stays, under a name that says
    /// that it is not all of it. The next entry may follow.
    public func breakOff() throws {
        broken = true
        guard let entry = open else { return }
        open = nil
        try? entry.handle.close()
        let path = members.removeLast().path
        guard entry.written > 0, let output else {
            try? FileManager.default.removeItem(at: entry.target)
            damaged.append(path); return
        }
        let folder = PublicPath.parent(of: path), wanted = Self.incomplete((path as NSString).lastPathComponent, folder: false)
        let name = try FileNaming.unique(wanted, folder: false) { names.contains(FileNaming.key(PublicPath.join(folder, $0))) }
        let kept = PublicPath.join(folder, name)
        try FileManager.default.moveItem(at: entry.target, to: PathPolicy.child(kept, of: output))
        names.insert(FileNaming.key(kept)); members.append(ArchiveMember(path: kept, size: entry.written, folder: false)); damaged.append(kept)
    }
    /// An entry that cannot be taken out at all.
    public func passOver(_ path: String) { broken = true; damaged.append(path) }

    /// The name of something that is not all of what it was. A long name gives way, never the word.
    public static func incomplete(_ name: String, folder: Bool) -> String {
        let parts = FileNaming.split(name, folder: folder), tail = " (incomplete)" + (parts.ext.isEmpty || parts.ext.utf8.count > 64 ? "" : "." + parts.ext)
        var stem = parts.stem
        // Room for a number behind it, should the name be taken.
        while stem.utf8.count + tail.utf8.count > 245 { stem.removeLast() }
        while let last = stem.last, last == " " || last == "." { stem.removeLast() }
        return FileNaming.accepted((stem.isEmpty ? "Item" : stem) + tail)
    }
    /// Whether reading failed because of the archive itself, as opposed to a password, a codec that is missing here, a full
    /// disk or a stop. Then what is whole in it may still come out.
    public static func isDamage(_ error: Error) -> Bool {
        if error is CancellationError || error is POSIXError || (error as NSError).domain == NSCocoaErrorDomain { return false }
        guard let error = error as? FMError else { return true }
        return ![protected, .tooLarge, .invalidPath, .nameTaken, .locked].contains(error) && !SystemArchive.isMissing(error)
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
