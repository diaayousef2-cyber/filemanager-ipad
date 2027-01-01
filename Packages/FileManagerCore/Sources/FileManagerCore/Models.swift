import Foundation
import CGuard
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum FMError: LocalizedError, Equatable {
    case invalidPath, invalidData, locked, tooLarge, unsupported(String)
    /// The name is taken.
    case nameTaken
    /// Something is not what it was when the work on it began: replaced, moved or edited meanwhile.
    case conflict
    case wrongPasscode
    case lockedOut(seconds: Int)
    public var errorDescription: String? {
        switch self {
        case .invalidPath: return "This name or location is not allowed."
        case .invalidData: return "The file is incomplete, damaged, or not a supported backup."
        case .locked: return "Open the library again to continue."
        case .tooLarge: return "This operation exceeds the safe memory or file size limit."
        case .nameTaken: return "An item already uses that name."
        case .conflict: return "This item was changed or moved in the meantime. Try again."
        case .unsupported(let message): return message
        case .wrongPasscode: return "Incorrect passcode."
        case .lockedOut(let seconds): return "Too many incorrect attempts. Try again in " + FMError.duration(seconds) + "."
        }
    }
    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return seconds <= 1 ? "1 second" : "\(seconds) seconds" }
        let minutes = (seconds + 59) / 60
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}
public enum PathPolicy {
    // The filesystem and CGuard use UTF-8 components. Borrow contiguous bytes
    // instead of allocating an Array and iterating Swift Characters per record.
    private static func accepts(_ value: String, component: Bool, existing: Bool = false) -> Bool {
        guard value.utf8.count <= (component ? 255 : 4096) else { return false }
        var text = value
        return text.withUTF8 { bytes in
            (existing ? fm_existing_path(bytes.baseAddress, bytes.count) : fm_safe_path(bytes.baseAddress, bytes.count)) == 1 &&
                (!component || !bytes.contains(UInt8(ascii: "/")))
        }
    }
    public static func validate(_ path: String) throws {
        guard accepts(path, component: false) else { throw FMError.invalidPath }
    }
    public static func filename(_ name: String) throws {
        guard accepts(name, component: true) else { throw FMError.invalidPath }
    }
    /// The path of something another app may have named. The Files app and computers allow names this app does not
    /// give ("R.E.M.", "12:30"): what bears one must still be listed, opened, moved and deleted.
    public static func existing(_ path: String) throws {
        guard accepts(path, component: false, existing: true) else { throw FMError.invalidPath }
    }
    public static func child(_ path: String, of root: URL) throws -> URL {
        try existing(path)
        #if os(Windows)
        return root.appendingPathComponent(path) // The host checks run where links need no refusing.
        #else
        var info = stat()
        if root.path.withCString({ lstat($0, &info) }) == 0 {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw FMError.invalidPath }
        } else if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let result = canonicalRoot.appendingPathComponent(path).standardizedFileURL
        guard result.path.hasPrefix(canonicalRoot.path + "/") else { throw FMError.invalidPath }
        // resolvingSymlinksInPath alone does not resolve a nonexistent leaf on Apple platforms.
        // Inspect each existing ancestor, including dangling links, before accepting a new path.
        var current = canonicalRoot
        for component in path.split(separator: "/") {
            current.appendPathComponent(String(component))
            var info = stat()
            if current.path.withCString({ lstat($0, &info) }) == 0 {
                guard info.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK) else { throw FMError.invalidPath }
            } else if errno == ENOENT { break }
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return result
        #endif
    }
}
public struct LibraryItem: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var size: Int64
    public var modified: Date
    /// The few items with a chosen thumbnail or a description share one immutable box for them, so
    /// listing or searching a large library copies a pointer instead of 230 mostly empty bytes.
    private var extras: Extras?
    public var parent: UUID?
    public var contentID: UUID?
    public var folder: Bool
    /// Set while the item sits in Recently Deleted. Its descendants are hidden with it.
    public var trashed: Date?
    /// When the item entered the library (import, creation or copy), and the original's
    /// creation date. Moves and renames keep both. Absent on items from before these existed.
    public var added: Date?
    public var created: Date?
    public var storageID: UUID { contentID ?? id }
    public init(id: UUID = UUID(), parent: UUID? = nil, name: String, folder: Bool = false, size: Int64 = 0) {
        let now = Date()
        self.init(id: id, parent: parent, name: name, folder: folder, size: size, modified: now)
        added = now; created = now
    }
    /// A record read from the inventory: nothing about it is new.
    init(id: UUID, parent: UUID?, name: String, folder: Bool, size: Int64, modified: Date) {
        self.id = id; self.parent = parent; self.name = name; self.folder = folder; self.size = size; self.modified = modified
    }
    /// A video's chosen thumbnail (still or live, and its square crop); nil is automatic.
    public var thumbnail: ThumbnailChoice? {
        get { extras?.thumbnail }
        set { extras = Extras(thumbnail: newValue, annotation: extras?.annotation) }
    }
    /// Optional searchable description, persistent A–B range and folder art.
    /// Stored in the authenticated inventory journal with this record.
    public var annotation: ItemAnnotation? {
        get { extras?.annotation }
        set { extras = Extras(thumbnail: extras?.thumbnail, annotation: newValue) }
    }
    public var ext: String { (name as NSString).pathExtension.lowercased() }
    public var kind: FileKind { folder ? .folder : FileKind(extension: ext) }

    private final class Extras: Hashable, Sendable {
        let thumbnail: ThumbnailChoice?
        let annotation: ItemAnnotation?
        /// Nil when there is nothing to keep.
        init?(thumbnail: ThumbnailChoice?, annotation: ItemAnnotation?) {
            guard thumbnail != nil || annotation != nil else { return nil }
            self.thumbnail = thumbnail; self.annotation = annotation
        }
        static func == (a: Extras, b: Extras) -> Bool { a === b || (a.thumbnail == b.thumbnail && a.annotation == b.annotation) }
        func hash(into hasher: inout Hasher) { hasher.combine(thumbnail); hasher.combine(annotation) }
    }
}
public enum FileKind: String, CaseIterable, Sendable {
    case folder, image, video, audio, pdf, text, html, archive, document
    private static let images: Set<String> = ["jpg", "jpeg", "jfif", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp", "avif", "dng", "ico", "jxl"]
    private static let texts: Set<String> = [
        "txt", "text", "md", "markdown", "json", "xml", "csv", "tsv", "log", "srt", "vtt", "rtf", "ini", "cfg", "conf", "toml", "yaml", "yml",
        "swift", "js", "mjs", "cjs", "ts", "tsx", "jsx", "css", "scss", "less", "py", "rb", "php", "java", "kt", "kts", "go", "rs", "c", "h",
        "cc", "cpp", "hpp", "m", "mm", "cs", "sh", "bash", "zsh", "fish", "ps1", "bat", "sql", "lua", "pl", "r", "dart", "scala", "tex", "bib",
        "gradle", "properties", "gitignore", "dockerfile", "make", "cmake", "env", "diff", "patch"
    ]
    private static let archives: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "lz", "lzma", "zst", "tzst", "lz4", "cpio", "iso", "xar", "cab", "lha", "lzh", "jar", "apk", "ipa"]
    public init(extension ext: String) {
        let ext = ext.lowercased()
        let media = BrowserMediaKind.from(fileExtension: ext)
        if Self.images.contains(ext) { self = .image }
        else if media == .video || media.isManifest { self = .video }
        else if media == .audio { self = .audio }
        else if ext == "pdf" { self = .pdf }
        else if Self.texts.contains(ext) { self = .text }
        else if ["html", "htm", "xhtml"].contains(ext) { self = .html }
        else if Self.archives.contains(ext) { self = .archive }
        else { self = .document }
    }
    public var media: Bool { self == .image || self == .video || self == .audio }
    public var symbol: String {
        switch self {
        case .folder: return "folder.fill"
        case .image: return "photo"
        case .video: return "play.rectangle.fill"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .text: return "doc.text"
        case .html: return "globe"
        case .archive: return "archivebox"
        case .document: return "doc"
        }
    }
    public var title: String {
        switch self {
        case .folder: return "Folder"
        case .image: return "Image"
        case .video: return "Video"
        case .audio: return "Audio"
        case .pdf: return "PDF Document"
        case .text: return "Text"
        case .html: return "Web Page"
        case .archive: return "Archive"
        case .document: return "Document"
        }
    }
    /// Stable ordering used when sorting by kind.
    public var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// Totals for a folder subtree. Hidden, linked and trashed content is excluded.
public struct FolderStatistics: Sendable, Equatable {
    public var files = 0
    public var folders = 0
    public var bytes: Int64 = 0
    public init(files: Int = 0, folders: Int = 0, bytes: Int64 = 0) { self.files = files; self.folders = folders; self.bytes = bytes }
    /// Logical sizes can exceed the physical volume for sparse files. Never wrap the total
    /// or leave a partially updated result when the count cannot be represented.
    mutating func addFile(bytes size: Int64) throws {
        guard size >= 0 else { throw FMError.invalidData }
        let total = bytes.addingReportingOverflow(size)
        guard !total.overflow, files < Int.max else { throw FMError.tooLarge }
        files += 1; bytes = total.partialValue
    }
}

/// Collision-free names that stay inside the 255-byte component limit.
public enum FileNaming {
    public enum Style: Sendable { case number, copy }
    /// What computers leave in folders for themselves. Everything else with a dot in front is the owner's.
    public static func isLeftover(_ name: String) -> Bool {
        name.hasPrefix("._") || [".DS_Store", ".localized", ".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100", "__MACOSX"].contains(name)
    }
    /// Splits "Report (2).pdf" into ("Report", "pdf"). Folders keep dots in their name.
    public static func split(_ name: String, folder: Bool) -> (stem: String, ext: String) {
        guard !folder else { return (name, "") }
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        guard !ext.isEmpty, !stem.isEmpty else { return (name, "") }
        return (stem, ext)
    }
    /// The base name without a previous collision suffix and the number that suffix carried,
    /// so retries count upward: "Report (2)" → ("Report", 2), "Clip copy" → ("Clip", 1).
    static func base(_ stem: String, style: Style) -> (base: String, number: Int) {
        let pattern = style == .number ? #" \((\d{1,5})\)$"# : #" copy(?: (\d{1,5}))?$"#
        guard let range = stem.range(of: pattern, options: .regularExpression) else { return (stem, 0) }
        let base = String(stem[..<range.lowerBound])
        guard !base.isEmpty else { return (stem, 0) }
        let digits = stem[range].filter(\.isASCII).filter(\.isNumber)
        return (base, Int(String(digits)) ?? 1)
    }
    public static func candidate(_ name: String, folder: Bool, style: Style, index: Int) -> String {
        guard index > 0 else { return name }
        let parts = split(name, folder: folder)
        let parsed = base(parts.stem, style: style)
        let number = parsed.number + index
        let suffix: String
        switch style {
        case .number: suffix = " (\(number))"
        case .copy: suffix = number == 1 ? " copy" : " copy \(number)"
        }
        let tail = suffix + (parts.ext.isEmpty ? "" : "." + parts.ext)
        var stem = parsed.base
        if stem.utf8.count + tail.utf8.count > 255 {
            while !stem.isEmpty && stem.utf8.count + tail.utf8.count > 255 { stem.removeLast() }
            while let last = stem.last, last == " " || last == "." { stem.removeLast() }
        }
        return (stem.isEmpty ? "Item" : stem) + tail
    }
    /// The nearest name this app gives: for files and folders that come with a name of their own.
    public static func accepted(_ name: String, otherwise: String = "Item") -> String {
        if (try? PathPolicy.filename(name)) != nil { return name }
        var text = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            scalar.value < 32 || scalar.value == 127 || "/\\:".unicodeScalars.contains(scalar) ? "_" : scalar
        }))
        if text.utf8.count > 255 {
            // Other systems count letters, not bytes: a long Arabic name is twice as long here. The ending says what it is.
            let ending = (text as NSString).pathExtension, tail = ending.isEmpty || ending.utf8.count > 16 ? "" : "." + ending
            text.removeLast(tail.count)
            while text.utf8.count + tail.utf8.count > 255 { text.removeLast() }
            while !tail.isEmpty, let last = text.last, last == "." || last == " " { text.removeLast() }
            text += tail
        }
        while let last = text.last, last == "." || last == " " { text.removeLast() }
        return (try? PathPolicy.filename(text)) != nil ? text : otherwise
    }
    /// `taken` receives a candidate and reports whether that name is unavailable.
    public static func unique(_ name: String, folder: Bool, style: Style = .number, limit: Int = 10_000, taken: (String) throws -> Bool) throws -> String {
        try PathPolicy.filename(name)
        for index in 0..<max(1, limit) {
            let value = candidate(name, folder: folder, style: style, index: style == .copy ? index + 1 : index)
            if (try? PathPolicy.filename(value)) != nil, !(try taken(value)) { return value }
        }
        throw FMError.nameTaken
    }
    private static let neutral = Locale(identifier: "en_US_POSIX")
    /// Case- and diacritic-insensitive comparison key, matching APFS and the vault. Plain names,
    /// which are nearly all of them, need no Unicode folding: that is 20 times faster.
    public static func key(_ name: String) -> String {
        var name = name
        var plain = true, capitals = false
        name.withUTF8 { bytes in
            for byte in bytes {
                if byte >= 0x80 { plain = false; return }
                if (65...90).contains(byte) { capitals = true }
            }
        }
        guard plain else { return name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: neutral) }
        guard capitals else { return name }
        return name.withUTF8 { bytes in
            String(unsafeUninitializedCapacity: bytes.count) { target in
                for (index, byte) in bytes.enumerated() { target[index] = (65...90).contains(byte) ? byte | 0x20 : byte }
                return bytes.count
            }
        }
    }
}

public struct FolderSequence: Sendable {
    public static let anchors = ["Documents", "Downloads", "Pictures", "Projects"]
    public static let code = ["Projects", "Pictures", "Documents", "Projects", "Downloads"]
    private var recent: [String] = []
    private var last: Date = .distantPast
    /// Seconds between two taps after which it begins anew. Longer only for the demo files, on a slow test computer.
    public var patience: TimeInterval = 12
    public init() {}
    public mutating func tap(_ name: String, now: Date = Date()) -> Bool {
        if now.timeIntervalSince(last) > patience { recent.removeAll(keepingCapacity: true) }
        last = now
        recent.append(name)
        if recent.count > Self.code.count { recent.removeFirst() }
        if recent == Self.code { reset(); return true }
        return false
    }
    public mutating func reset() { recent.removeAll(keepingCapacity: true); last = .distantPast }
}
