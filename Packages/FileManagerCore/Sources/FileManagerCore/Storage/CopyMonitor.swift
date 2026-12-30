import Foundation

/// How far a copy is, and the switch that holds it. A copy asks it between its steps; while it is held the
/// copy waits where it is and goes on from there.
public final class CopyMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var bytes: Int64 = 0
    private let report: @Sendable (Int64) -> Void
    public init(report: @escaping @Sendable (Int64) -> Void = { _ in }) { self.report = report }

    public var isHeld: Bool { lock.withLock { held } }
    public func hold(_ value: Bool) { lock.withLock { held = value } }
    public func add(_ count: Int64) {
        guard count != 0 else { return }
        report(lock.withLock { bytes += count; return bytes })
    }
    /// For work that blocks, on a thread of its own.
    public func pass() throws {
        try Task.checkCancellation()
        while isHeld { Thread.sleep(forTimeInterval: 0.05); try Task.checkCancellation() }
    }
    /// For work that waits.
    public func passed() async throws {
        try Task.checkCancellation()
        while isHeld { try await Task.sleep(for: .milliseconds(100)) }
    }

    /// The bytes of a file, or of everything in a folder.
    public static func size(of url: URL) -> Int64 {
        func length(_ attributes: [FileAttributeKey: Any]?) -> Int64 {
            attributes?[.type] as? FileAttributeType == .typeRegular ? (attributes?[.size] as? NSNumber)?.int64Value ?? 0 : 0
        }
        let own = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard own?[.type] as? FileAttributeType == .typeDirectory else { return length(own) }
        guard let files = FileManager.default.enumerator(atPath: url.path) else { return 0 }
        var total: Int64 = 0
        while files.nextObject() != nil {
            if Task.isCancelled { return total }
            total += length(files.fileAttributes)
        }
        return total
    }

    /// Copies a file or a folder with everything in it, as `FileManager.copyItem` does, telling how far it is.
    public func copy(_ source: URL, to destination: URL) throws {
        try pass()
        #if canImport(Darwin)
        final class Progress { let monitor: CopyMonitor; var file: Int64 = 0; var stopped: Error?; init(_ monitor: CopyMonitor) { self.monitor = monitor } }
        guard let state = copyfile_state_alloc() else { throw CocoaError(.fileWriteUnknown) }
        let progress = Progress(self)
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, from, _, context in
            guard let context else { return COPYFILE_CONTINUE }
            let progress = Unmanaged<Progress>.fromOpaque(context).takeUnretainedValue()
            do { try progress.monitor.pass() } catch { progress.stopped = error; return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                    progress.monitor.add(Int64(copied) - progress.file); progress.file = Int64(copied)
                }
            } else if what == COPYFILE_RECURSE_FILE {
                if stage == COPYFILE_START { progress.file = 0 }
                else if stage == COPYFILE_FINISH, let from {
                    var info = stat()
                    if lstat(from, &info) == 0, info.st_mode & S_IFMT == S_IFREG { progress.monitor.add(Int64(info.st_size) - progress.file) }
                    progress.file = 0
                }
            }
            // An error of one file ends the copy; `copyfile` then says which.
            return stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(progress).toOpaque()) == 0
        else { throw CocoaError(.fileWriteUnknown) }
        var info = stat()
        let folder = lstat(source.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        let flags = UInt32(COPYFILE_ALL) | UInt32(COPYFILE_EXCL) | UInt32(COPYFILE_NOFOLLOW_SRC) | UInt32(COPYFILE_CLONE) | (folder ? UInt32(COPYFILE_RECURSIVE) : 0)
        let result = copyfile(source.path, destination.path, state, copyfile_flags_t(flags)), code = errno
        withExtendedLifetime(progress) {}
        if result != 0 {
            // Only the caller owns its staging path. Never remove an existing destination on failure.
            throw progress.stopped ?? CocoaError(code == ENOSPC ? .fileWriteOutOfSpace : code == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown,
                                                 userInfo: [NSFilePathErrorKey: source.path, NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
        }
        if !folder { add(Int64(info.st_size) - progress.file) }
        #else
        try FileManager.default.copyItem(at: source, to: destination)
        add(Self.size(of: destination))
        #endif
        try pass()
    }
}
