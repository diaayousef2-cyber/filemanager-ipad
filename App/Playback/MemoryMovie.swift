import AVFoundation

/// An MP4 held in memory, for Apple's decoder to read: a clip that was a transport stream, or a video's
/// backward copy.
final class MemoryMovie: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    private let queue = DispatchQueue(label: "FileManager.memory-movie", qos: .userInitiated)
    let bytes: MemoryMovieBytes

    convenience init(_ data: Data) { self.init(MemoryMovieBytes(data)) }
    private init(_ bytes: MemoryMovieBytes) {
        self.bytes = bytes
        asset = AVURLAsset(url: URL(string: "fm-memory://local/" + UUID().uuidString + ".mp4")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    /// The same movie for a new player (the system's media services started again).
    func again() -> MemoryMovie { MemoryMovie(bytes) }
    /// Nothing of it stays in memory, whoever still holds it.
    func empty() { bytes.clear() }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let size = bytes.count else { request.finishLoading(with: CancellationError()); return true }
        if let info = request.contentInformationRequest {
            info.contentType = AVFileType.mp4.rawValue; info.contentLength = Int64(size); info.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            guard let range = Self.readRange(size: size, offset: wanted.requestedOffset, current: wanted.currentOffset,
                                             length: wanted.requestedLength, toEnd: wanted.requestsAllDataToEndOfResource)
            else { request.finishLoading(with: CocoaError(.fileReadCorruptFile)); return true }
            var at = range.lowerBound
            while at < range.upperBound, !request.isCancelled {
                let next = at + min(range.upperBound - at, 4 * 1_048_576)
                guard let chunk = bytes.chunk(at..<next) else { request.finishLoading(with: CancellationError()); return true }
                wanted.respond(with: chunk); at = next
            }
        }
        if !request.isCancelled { request.finishLoading() }
        return true
    }

    /// AVFoundation may request a range beyond EOF. Clamp it without ever adding
    /// an untrusted request length to an offset before knowing the addition fits.
    static func readRange(size: Int, offset: Int64, current: Int64, length: Int, toEnd: Bool) -> Range<Int>? {
        guard size >= 0, offset >= 0, current >= 0, toEnd || length >= 0 else { return nil }
        let base = Int(min(Int64(size), offset)), start = Int(min(Int64(size), max(offset, current)))
        let end = toEnd ? size : base + min(size - base, length)
        return min(start, end)..<end
    }
}

/// Decoder recovery creates another AVURLAsset, but not another private movie lifetime.
/// Revoking any generation revokes them all synchronously, including requests already
/// streaming on another loader queue. At most one already-issued chunk per reader remains.
final class MemoryMovieBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    init(_ data: Data) { self.data = data }
    var count: Int? { lock.withLock { data?.count } }
    func clear() { lock.withLock { data = nil } }
    func chunk(_ range: Range<Int>) -> Data? {
        lock.withLock {
            guard let data, range.lowerBound >= 0, range.upperBound <= data.count else { return nil }
            return data.subdata(in: data.startIndex + range.lowerBound..<data.startIndex + range.upperBound)
        }
    }
}
