#if canImport(Darwin)
import Foundation

/// Synchronous, seekable pull stream for VLCKit's documented NSInputStream callbacks: a private file, decrypted in
/// memory as it is read, or an MPEG recording whose clock is put right on the way (`MPEGInfo.patch`).
/// It never creates a plaintext file, exposes a borrowed buffer, or owns the vault lease.
public final class MediaInputStream: InputStream, @unchecked Sendable {
    public let size: UInt64
    private let fetch: (UInt64, UnsafeMutablePointer<UInt8>, Int) throws -> Int
    private let mpeg: MPEGInfo?
    /// The part read last, its timestamps already shifted.
    private var part: [UInt8] = []
    private var partStart: UInt64 = 0
    private static let partSize = 262_144
    private let mutex = NSLock()
    private var position: UInt64 = 0
    private var state: Stream.Status = .notOpen
    private var failure: Error?
    public override var streamStatus: Stream.Status { mutex.lock(); defer { mutex.unlock() }; return state }
    public override var streamError: Error? { mutex.lock(); defer { mutex.unlock() }; return failure }
    public override var hasBytesAvailable: Bool { mutex.lock(); defer { mutex.unlock() }; return state == .open && position < size }
    /// True once the player that read this stream is gone: it never opens again.
    private var retired = false
    public init(reader: CryptoReader, mpeg: MPEGInfo? = nil) {
        size = reader.size; self.mpeg = mpeg
        fetch = { try reader.read(offset: $0, into: $1, count: $2) }
        super.init(data: Data())
    }
    public init(url: URL, mpeg: MPEGInfo) throws {
        let handle = try FileHandle(forReadingFrom: url)
        size = try handle.seekToEnd(); self.mpeg = mpeg
        fetch = { offset, buffer, count in
            let n = pread(handle.fileDescriptor, buffer, count, off_t(offset))
            guard n >= 0 else { throw CocoaError(.fileReadUnknown) }
            return n
        }
        super.init(data: Data())
    }
    /// VLC closes the stream at the end of the media and opens it again to play it once more
    /// (repeat, a loop restarted after the end). VLCKit opens only a stream that reports "not open",
    /// so a closed stream reports exactly that and reopens from its start.
    public override func open() {
        mutex.lock(); defer { mutex.unlock() }
        guard !retired, state == .notOpen || state == .closed || state == .atEnd else { return }
        position = 0; failure = nil
        do { try check(); state = .open }
        catch { failure = error; state = .error }
    }
    public override func close() {
        mutex.lock(); defer { mutex.unlock() }
        position = 0; part = []; state = retired ? .closed : .notOpen
    }
    /// The player is let go: reads fail from now on (VLC may still read while it stops) and the
    /// stream stays closed.
    public func retire() { mutex.lock(); defer { mutex.unlock() }; retired = true; part = []; state = .closed }
    public override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        mutex.lock(); defer { mutex.unlock() }
        guard len >= 0, state == .open || state == .atEnd else { return -1 }
        do {
            let n = try mpeg == nil ? fetch(position, buffer, min(len, CryptoReader.chunkSize)) : patched(buffer, len)
            position += UInt64(n)
            if position == size { state = .atEnd }
            return n
        } catch { failure = error; state = .error; return -1 }
    }
    /// Nothing read: only whether the file may still be.
    private func check() throws { var none: UInt8 = 0; _ = try fetch(0, &none, 0) }
    private func patched(_ buffer: UnsafeMutablePointer<UInt8>, _ len: Int) throws -> Int {
        guard position < size, len > 0 else { try check(); return 0 }
        if part.isEmpty || position < partStart || position >= partStart + UInt64(part.count) { try load() } else { try check() }
        let from = Int(position - partStart), n = min(len, part.count - from)
        part.withUnsafeBufferPointer { buffer.update(from: $0.baseAddress! + from, count: n) }
        return n
    }
    /// A little more is read on both sides, so that a timestamp across the edge is seen whole.
    private func load() throws {
        part = []
        let start = position - position % UInt64(Self.partSize), before = min(UInt64(MPEGInfo.margin), start)
        let wanted = Int(min(UInt64(Self.partSize + MPEGInfo.margin) + before, size - start + before))
        var bytes = [UInt8](repeating: 0, count: wanted), done = 0
        while done < wanted {
            let n = try bytes.withUnsafeMutableBufferPointer { try fetch(start - before + UInt64(done), $0.baseAddress! + done, wanted - done) }
            guard n > 0 else { throw CocoaError(.fileReadCorruptFile) }
            done += n
        }
        bytes.withUnsafeMutableBytes { mpeg?.patch($0, at: start - before) }
        let end = min(wanted, Int(before) + Self.partSize)
        partStart = start; part = Array(bytes[Int(before)..<end])
    }
    public override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool {
        buffer.pointee = nil; len.pointee = 0; return false
    }
    public override func property(forKey key: Stream.PropertyKey) -> Any? {
        mutex.lock(); defer { mutex.unlock() }
        return key == .fileCurrentOffsetKey ? NSNumber(value: position) : nil
    }
    public override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        mutex.lock(); defer { mutex.unlock() }
        guard key == .fileCurrentOffsetKey, state == .open || state == .atEnd,
              let number = property as? NSNumber, let offset = UInt64(number.stringValue), offset <= size else { return false }
        do { try check() } catch { failure = error; state = .error; return false }
        position = offset; state = offset == size ? .atEnd : .open; return true
    }
    // VLCKit uses blocking callbacks. No run-loop/event-driven stream is advertised.
    public override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    public override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
}
#endif
