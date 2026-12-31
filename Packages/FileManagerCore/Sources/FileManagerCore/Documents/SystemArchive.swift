import Foundation
#if os(Windows)
import WinSDK
#endif

/// iPadOS' own archive library, the one its Files app uses. It opens what the copy inside the app was built without
/// (7z as usually packed, xz, bzip2, and Zstandard and LZ4 where the system has them) and makes tar and 7z files.
/// Building the app's own copy with these codecs would change nothing: VLCKit brings a second copy with the same
/// function names, and that one is linked first. So the functions are looked up here by hand, in this one library.
/// Without it only the kinds the app reads by itself remain, and the owner is told.
public final class SystemArchive: @unchecked Sendable {
    public static let shared = SystemArchive()

    private typealias Handle = OpaquePointer
    private typealias Text = UnsafePointer<CChar>
    private typealias Make = @convention(c) () -> Handle?
    private typealias Act = @convention(c) (Handle) -> Int32
    private typealias Tell = @convention(c) (Handle) -> Text?
    private typealias Measure = @convention(c) (Handle) -> Int64
    private typealias Mode = @convention(c) (Handle) -> UInt16
    private typealias SetNumber = @convention(c) (Handle, Int64) -> Void
    private typealias Version = @convention(c) () -> Text?

    private let library: UnsafeMutableRawPointer
    private init?() {
        #if canImport(Darwin)
        guard let library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        #elseif os(Windows)
        guard let module = LoadLibraryA("archiveint.dll") else { return nil }
        let library = UnsafeMutableRawPointer(module)
        #else
        guard let library = dlopen("libarchive.so.13", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        #endif
        self.library = library
    }
    private func function<Function>(_ name: String, _: Function.Type = Function.self) throws -> Function {
        #if os(Windows)
        let found = GetProcAddress(library.assumingMemoryBound(to: HINSTANCE__.self), name).map { unsafeBitCast($0, to: UnsafeMutableRawPointer.self) }
        #else
        let found = dlsym(library, name)
        #endif
        guard let found else { throw Self.noFunction }
        return unsafeBitCast(found, to: Function.self)
    }

    private static let noFunction = FMError.unsupported("This iPadOS cannot open or make this kind of archive.")
    private static func missing(_ codec: Codec) -> FMError { .unsupported("This archive is packed with " + codec.title + ", which this iPadOS cannot open.") }
    /// Nothing is wrong with the archive: this system cannot read its kind.
    static func isMissing(_ error: FMError) -> Bool { error == noFunction || Codec.allCases.contains { missing($0) == error } }

    // MARK: Which archives are for it

    private enum Codec: String, CaseIterable {
        case lzma, bzlib, libzstd, liblz4
        var title: String { switch self { case .lzma: "LZMA"; case .bzlib: "bzip2"; case .libzstd: "Zstandard"; case .liblz4: "LZ4" } }
        var version: String { "archive_" + (self == .lzma ? "liblzma" : rawValue) + "_version" }
    }
    /// By the first bytes, not the name. Nil: a kind the app reads by itself, or none at all.
    private static func codecs(_ head: Data) -> [Codec]? {
        let head = [UInt8](head.prefix(6))
        func starts(_ bytes: [UInt8]) -> Bool { head.starts(with: bytes) }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) || starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0]) || starts(Array("LZIP".utf8)) || starts([0x5D, 0, 0]) { return [.lzma] }
        if starts(Array("BZh".utf8)) { return [.bzlib] }
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { return [.libzstd] }
        if starts([0x04, 0x22, 0x4D, 0x18]) { return [.liblz4] }
        // gzip: the app's own copy knows a packed tar, but not a single packed file.
        return starts([0x1F, 0x8B]) ? [] : nil
    }
    public static func wants(_ head: Data) -> Bool { codecs(head) != nil }

    // MARK: Reading

    /// - Parameter salvaging: a damaged archive gives what can be read of it (`ArchiveUnpacker.damaged` names the rest).
    public func read(_ url: URL, into unpacker: ArchiveUnpacker, salvaging: Bool = false) throws {
        let handle = try FileHandle(forReadingFrom: url)
        let head = try handle.read(upToCount: 6) ?? Data()
        try handle.close()
        // Without the codec the library would look for a program to do it, which there is not on an iPad.
        for codec in Self.codecs(head) ?? [] where (try? function(codec.version, Version.self))?() == nil {
            throw Self.missing(codec)
        }
        guard let archive = try function("archive_read_new", Make.self)() else { throw FMError.invalidData }
        let free: Act = try function("archive_read_free")
        defer { _ = free(archive) }
        for kind in ["filter_gzip", "filter_bzip2", "filter_xz", "filter_lzma", "filter_lzip", "filter_zstd", "filter_lz4",
                     "format_7zip", "format_tar", "format_cpio", "format_ar", "format_xar", "format_zip", "format_raw"] {
            _ = try function("archive_read_support_" + kind, Act.self)(archive)
        }
        // Whole ones of these the app's own copy reads, but it does not go on behind damage.
        if salvaging {
            for kind in ["rar", "rar5", "cab", "lha", "iso9660"] { _ = (try? function("archive_read_support_format_" + kind, Act.self))?(archive) }
        }
        let openFile: @convention(c) (Handle, Text, Int) -> Int32 = try function("archive_read_open_filename")
        let next: @convention(c) (Handle, UnsafeMutablePointer<Handle?>) -> Int32 = try function("archive_read_next_header")
        let block: @convention(c) (Handle, UnsafeMutablePointer<UnsafeRawPointer?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int64>) -> Int32 = try function("archive_read_data_block")
        let format: Act = try function("archive_format"), filters: Act = try function("archive_filter_count")
        let nameUTF8: Tell = try function("archive_entry_pathname_utf8"), name: Tell = try function("archive_entry_pathname")
        let symlink: Tell = try function("archive_entry_symlink"), hardlink: Tell = try function("archive_entry_hardlink")
        let sizeSet: Act = try function("archive_entry_size_is_set"), size: Measure = try function("archive_entry_size")
        let dated: Act = try function("archive_entry_mtime_is_set"), date: Measure = try function("archive_entry_mtime"), type: Mode = try function("archive_entry_filetype")
        let hiddenData: Act = try function("archive_entry_is_data_encrypted"), hiddenNames: Act = try function("archive_entry_is_metadata_encrypted")

        try Self.withUTF8Names {
            guard url.withUnsafeFileSystemRepresentation({ path in path.map { openFile(archive, $0, 65_536) } ?? -30 }) == 0 else { throw failure(archive) }
            var stumbles = 0
            while true {
                try Task.checkCancellation()
                var found: Handle?
                let status = next(archive, &found)
                if status == 1 { return }
                guard status == 0 || status == -20, let entry = found else {
                    guard salvaging else { throw failure(archive) }
                    try unpacker.breakOff(); stumbles += 1
                    // After a fatal error the library gives nothing more.
                    if status == -30 || stumbles > 1_000 { return }
                    continue
                }
                // One packed file without an archive around it. Never something that is not packed at all: that is damage.
                let single = format(archive) == 0x90000
                guard !single || filters(archive) > 1 else { throw failure(archive) }
                guard let text = nameUTF8(entry) ?? name(entry) else { throw FMError.invalidData }
                let mode = type(entry) & 0xF000, folder = mode == 0x4000
                let item = ArchiveItem(path: single ? url.deletingPathExtension().lastPathComponent : String(cString: text), size: sizeSet(entry) != 0 ? size(entry) : nil, folder: folder,
                                       ordinary: symlink(entry) == nil && hardlink(entry) == nil && (folder || mode == 0x8000), encrypted: hiddenData(entry) != 0 || hiddenNames(entry) != 0,
                                       modified: dated(entry) != 0 ? Date(timeIntervalSince1970: Double(date(entry))) : nil)
                // An entry that is not read is passed over by the next step.
                do { guard try unpacker.begin(item) else { continue } } catch FMError.invalidPath where salvaging { unpacker.passOver(item.path); continue }
                var whole = true
                while true {
                    var bytes: UnsafeRawPointer?, count = 0, offset: Int64 = 0
                    let status = block(archive, &bytes, &count, &offset)
                    if status == 1 { break }
                    // A warning here says that the checksum is wrong: the file came out, but not as it went in.
                    guard status == 0 else {
                        guard salvaging else { throw failure(archive) }
                        whole = false; break
                    }
                    guard let bytes, count > 0 else { continue }
                    do { try unpacker.write(Data(bytes: bytes, count: count), at: offset) } catch FMError.invalidData where salvaging { whole = false; break }
                }
                if whole { try unpacker.finish() } else { try unpacker.breakOff() }
            }
        }
    }
    private func failure(_ archive: Handle) -> Error {
        if (try? function("archive_read_has_encrypted_entries", Act.self))?(archive) ?? 0 > 0 { return ArchiveUnpacker.protected }
        let said = (try? function("archive_error_string", Tell.self))?(archive).map { String(cString: $0) } ?? ""
        return FMError.unsupported("The archive is damaged or of a kind that cannot be opened." + (said.isEmpty ? "" : " (" + said + ")"))
    }

    // MARK: Making

    /// Packs a folder with everything in it into a new file. Links are left out, as when extracting.
    public func pack(_ folder: URL, as format: ArchiveFormat, to output: URL) throws {
        guard let archive = try function("archive_write_new", Make.self)() else { throw FMError.invalidData }
        let free: Act = try function("archive_write_free")
        defer { _ = free(archive) }
        func check(_ status: Int32) throws { guard status == 0 || status == -20 else { throw failure(archive) } }
        try check(function("archive_write_set_format_" + (format == .sevenZip ? "7zip" : "pax_restricted"), Act.self)(archive))
        if format == .tarGzip { try check(function("archive_write_add_filter_gzip", Act.self)(archive)) }
        let openFile: @convention(c) (Handle, Text) -> Int32 = try function("archive_write_open_filename")
        let header: @convention(c) (Handle, Handle) -> Int32 = try function("archive_write_header")
        let data: @convention(c) (Handle, UnsafeRawPointer?, Int) -> Int = try function("archive_write_data")
        let make: Make = try function("archive_entry_new"), discard: @convention(c) (Handle) -> Void = try function("archive_entry_free")
        // In every form the formats ask for; older versions of the library do not work one out from another.
        let setName: @convention(c) (Handle, Text) -> Int32 = try function("archive_entry_update_pathname_utf8"), setSize: SetNumber = try function("archive_entry_set_size")
        let setType: @convention(c) (Handle, UInt32) -> Void = try function("archive_entry_set_filetype"), setMode: @convention(c) (Handle, UInt16) -> Void = try function("archive_entry_set_perm")
        let setDate: @convention(c) (Handle, Int64, Int) -> Void = try function("archive_entry_set_mtime")
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]

        func add(_ url: URL, _ path: String, depth: Int) throws {
            try Task.checkCancellation()
            guard depth < 256 else { throw FMError.tooLarge }
            let values = try url.resourceValues(forKeys: keys), directory = values.isDirectory == true
            guard values.isSymbolicLink != true, directory || values.isRegularFile == true else { return }
            guard let entry = make() else { throw FMError.invalidData }
            defer { discard(entry) }
            let size = directory ? 0 : Int64(values.fileSize ?? 0)
            guard setName(entry, path) != 0 else { throw FMError.unsupported("“" + url.lastPathComponent + "” has a name this kind of archive cannot hold.") }
            setSize(entry, size); setType(entry, directory ? 0x4000 : 0x8000); setMode(entry, directory ? 0o755 : 0o644)
            setDate(entry, Int64((values.contentModificationDate ?? Date()).timeIntervalSince1970), 0)
            try check(header(archive, entry))
            guard !directory else {
                for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys)).sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where !ArchiveUnpacker.isLeftover(child.lastPathComponent) { try add(child, path + "/" + child.lastPathComponent, depth: depth + 1) }
                return
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var left = size
            while left > 0 {
                try Task.checkCancellation()
                let piece = try file.read(upToCount: Int(min(left, 1_048_576))) ?? Data()
                // It became shorter while it was read.
                guard !piece.isEmpty else { throw FMError.conflict }
                guard piece.withUnsafeBytes({ data(archive, $0.baseAddress, $0.count) }) == piece.count else { throw failure(archive) }
                left -= Int64(piece.count)
            }
        }
        try Self.withUTF8Names {
            try check(output.withUnsafeFileSystemRepresentation { path in path.map { openFile(archive, $0) } ?? -30 })
            try add(folder, folder.lastPathComponent, depth: 0)
            // Only now is the end written: a full disk shows here at the latest.
            try check(function("archive_write_close", Act.self)(archive))
        }
    }

    /// Names in other letters than A to Z are turned over by the C library, which goes by the language of the thread.
    private static func withUTF8Names<Value>(_ body: () throws -> Value) throws -> Value {
        #if canImport(Darwin) || canImport(Glibc)
        #if canImport(Glibc)
        let mask = Int32(1 << LC_CTYPE)
        let names = ["C.UTF-8", "en_US.UTF-8"]
        #else
        let mask = LC_CTYPE_MASK
        let names = ["en_US.UTF-8", "C.UTF-8", "UTF-8"]
        #endif
        guard let locale = names.lazy.compactMap({ (name: String) in newlocale(mask, name, nil) }).first else { return try body() }
        let before = uselocale(locale)
        defer { uselocale(before); freelocale(locale) }
        #endif
        return try body()
    }
}
