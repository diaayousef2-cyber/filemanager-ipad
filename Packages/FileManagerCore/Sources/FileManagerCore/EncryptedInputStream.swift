import Foundation

/// Synchronous, seekable pull stream for VLCKit's documented NSInputStream callbacks.
/// It never creates a plaintext file, exposes a borrowed buffer, or owns the vault lease.
public final class EncryptedInputStream: InputStream, @unchecked Sendable {
    private let reader: CryptoReader
    private let mutex = NSLock()
    private var position: UInt64 = 0
    private var state: Stream.Status = .notOpen
    private var failure: Error?
    public override var streamStatus: Stream.Status { mutex.lock(); defer { mutex.unlock() }; return state }
    public override var streamError: Error? { mutex.lock(); defer { mutex.unlock() }; return failure }
    public override var hasBytesAvailable: Bool { mutex.lock(); defer { mutex.unlock() }; return state == .open && position < reader.size }
    /// True once the player that read this stream is gone: it never opens again.
    private var retired = false
    public init(reader: CryptoReader) { self.reader = reader; super.init(data: Data()) }
    /// VLC closes the stream at the end of the media and opens it again to play it once more
    /// (repeat, a loop restarted after the end). VLCKit opens only a stream that reports "not open",
    /// so a closed stream reports exactly that and reopens from its start.
    public override func open() {
        mutex.lock(); defer { mutex.unlock() }
        guard !retired, state == .notOpen || state == .closed || state == .atEnd else { return }
        position = 0; failure = nil
        do { _ = try reader.read(offset: 0, count: 0); state = .open }
        catch { failure = error; state = .error }
    }
    public override func close() {
        mutex.lock(); defer { mutex.unlock() }
        position = 0; state = retired ? .closed : .notOpen
    }
    /// The player is let go: reads fail from now on (VLC may still read while it stops) and the
    /// stream stays closed.
    public func retire() { mutex.lock(); defer { mutex.unlock() }; retired = true; state = .closed }
    public override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        mutex.lock(); defer { mutex.unlock() }
        guard len >= 0, state == .open || state == .atEnd else { return -1 }
        do {
            let data = try reader.read(offset: position, count: min(len, CryptoReader.chunkSize))
            if !data.isEmpty { data.copyBytes(to: buffer, count: data.count); position += UInt64(data.count) }
            if position == reader.size { state = .atEnd }
            return data.count
        } catch { failure = error; state = .error; return -1 }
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
              let number = property as? NSNumber, let offset = UInt64(number.stringValue), offset <= reader.size else { return false }
        do { _ = try reader.read(offset: offset, count: 0) }
        catch { failure = error; state = .error; return false }
        position = offset; state = offset == reader.size ? .atEnd : .open; return true
    }
    // VLCKit uses blocking callbacks. No run-loop/event-driven stream is advertised.
    public override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    public override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
}
