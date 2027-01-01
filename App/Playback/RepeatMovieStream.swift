import Foundation
import FileManagerCore

/// VLCKit uses blocking read/seek callbacks. A stream owns just one
/// compressed clip and its expanded index; retirement releases both at once.
final class RepeatMovieStream: InputStream, @unchecked Sendable {
    private let mutex = NSLock()
    private var movie: RepeatMovie?
    private var cursor: UInt64 = 0
    private var state: Stream.Status = .notOpen

    init(_ movie: RepeatMovie) { self.movie = movie; super.init(data: Data()) }
    override var streamStatus: Stream.Status { mutex.lock(); defer { mutex.unlock() }; return state }
    override var streamError: Error? { nil }
    override var hasBytesAvailable: Bool {
        mutex.lock(); defer { mutex.unlock() }
        return state == .open && cursor < (movie?.length ?? 0)
    }
    override func open() {
        mutex.lock(); defer { mutex.unlock() }
        guard movie != nil, state == .notOpen || state == .atEnd else { return }
        cursor = 0; state = .open
    }
    override func close() {
        mutex.lock(); defer { mutex.unlock() }
        cursor = 0; state = movie == nil ? .closed : .notOpen
    }
    func retire() {
        mutex.lock(); defer { mutex.unlock() }
        movie = nil; state = .closed
    }
    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        mutex.lock(); defer { mutex.unlock() }
        guard let movie, len >= 0, state == .open || state == .atEnd else { return -1 }
        let size = movie.read(offset: cursor, into: buffer, count: min(len, 1_048_576))
        cursor += UInt64(size)
        if cursor == movie.length { state = .atEnd }
        return size
    }
    override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>) -> Bool {
        buffer.pointee = nil; len.pointee = 0; return false
    }
    override func property(forKey key: Stream.PropertyKey) -> Any? {
        mutex.lock(); defer { mutex.unlock() }
        return key == .fileCurrentOffsetKey ? NSNumber(value: cursor) : nil
    }
    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool {
        mutex.lock(); defer { mutex.unlock() }
        guard let movie, key == .fileCurrentOffsetKey, state == .open || state == .atEnd,
              let number = property as? NSNumber, let at = UInt64(number.stringValue), at <= movie.length else { return false }
        cursor = at; state = at == movie.length ? .atEnd : .open; return true
    }
    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
}
