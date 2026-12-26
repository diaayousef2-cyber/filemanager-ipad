import AVFoundation
import UniformTypeIdentifiers
import FileManagerCore

/// Gives AVFoundation an encrypted film or song piece by piece, as it asks for it.
final class EncryptedAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let reader: CryptoReader
    let asset: AVURLAsset
    private let type: String
    private let queue = DispatchQueue(label: "FileManager.encrypted-media", qos: .userInitiated)
    init?(reader: CryptoReader, name: String, sourceID: UUID) {
        self.reader = reader
        // AVFoundation associates native reads and metadata with the URL. Give each
        // open file an opaque identity stable across its consumers, never a vault name.
        let ext = (name as NSString).pathExtension.lowercased()
        let mediaType = Self.validSuffix(ext) ? UTType(filenameExtension: ext) : nil
        type = mediaType?.identifier ?? UTType.data.identifier
        var components = URLComponents()
        components.scheme = "fm-encrypted"; components.host = "local"
        components.path = "/" + sourceID.uuidString
        if let mediaType, mediaType.isDeclared, let canonical = mediaType.preferredFilenameExtension,
           Self.validSuffix(canonical) { components.path += "." + canonical }
        guard let url = components.url else { return nil }
        asset = AVURLAsset(url: url)
        super.init(); asset.resourceLoader.setDelegate(self, queue: queue)
    }
    private static func validSuffix(_ ext: String) -> Bool {
        (1...16).contains(ext.utf8.count) && ext.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    }
    /// The actual requested range, not a synthetic EOF after a burst of
    /// read-ahead. AVFoundation decides when it has enough and cancels.
    struct Range: Equatable {
        private(set) var offset: UInt64
        let end: UInt64
        init?(size: UInt64, requested: Int64, current: Int64, length: Int, toEnd: Bool) {
            guard requested >= 0, toEnd || length >= 0 else { return nil }
            offset = UInt64(max(requested, current))
            let start = UInt64(requested), available = size - min(size, start)
            end = toEnd ? size : min(size, start) + min(available, UInt64(length))
            guard offset <= end else { return nil }
        }
        var complete: Bool { offset == end }
        var nextCount: Int {
            let chunk = UInt64(CryptoReader.chunkSize)
            return Int(min(end - offset, chunk - offset % chunk))
        }
        mutating func accept(_ count: Int) throws {
            guard count > 0, count <= nextCount else { throw FMError.invalidData }
            offset += UInt64(count)
        }
    }

    private final class Job {
        let request: AVAssetResourceLoadingRequest
        var range: Range
        let readAhead: Bool
        var served: UInt64 = 0
        var lastTurn: UInt64
        init(_ request: AVAssetResourceLoadingRequest, _ range: Range, readAhead: Bool, turn: UInt64) {
            self.request = request; self.range = range; self.readAhead = readAhead; lastTurn = turn
        }
    }
    private var jobs: [Job] = []
    private var turn: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private static let burst: UInt64 = 6 * 1_048_576

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let size = Int64(exactly: reader.size) else { request.finishLoading(with: FMError.tooLarge); return true }
        if let info = request.contentInformationRequest { info.contentType = type; info.contentLength = size; info.isByteRangeAccessSupported = true }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        guard let range = Range(size: reader.size, requested: data.requestedOffset, current: data.currentOffset,
                                length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource) else {
            request.finishLoading(with: FMError.invalidData); return true
        }
        guard !range.complete else { request.finishLoading(); return true }
        jobs.append(Job(request, range, readAhead: data.requestsAllDataToEndOfResource, turn: turn))
        schedule(after: 0) // A new seek preempts even a pending read-ahead delay.
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeAll { $0.request === request }; schedule(after: 0)
    }

    private func schedule(after milliseconds: Int) {
        guard !jobs.isEmpty else { timer?.schedule(deadline: .distantFuture); return }
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.serve() }
            source.activate(); timer = source
        }
        timer?.schedule(deadline: .now() + .milliseconds(milliseconds))
    }
    deinit { timer?.cancel() }

    /// New seek requests get an immediate record; every fourth turn goes
    /// to the oldest unserved range so read-ahead cannot be starved forever.
    private func serve() {
        guard var job = jobs.last else { return }
        turn &+= 1
        if turn % 4 == 0 {
            for candidate in jobs where candidate.lastTurn < job.lastTurn { job = candidate }
        } else {
            for candidate in jobs.reversed() where candidate.served < job.served { job = candidate }
        }
        job.lastTurn = turn
        defer {
            // No unbounded intermediate buffer. Pace only speculative reads,
            // not finite demands, and give cancellations a turn between records.
            let urgent = jobs.contains { !$0.readAhead || $0.served < Self.burst }
            schedule(after: urgent ? 0 : 6)
        }
        func finish(_ error: Error?) {
            jobs.removeAll { $0 === job }
            guard !job.request.isCancelled else { return }
            if let error { job.request.finishLoading(with: error) } else { job.request.finishLoading() }
        }
        guard !job.request.isCancelled, let data = job.request.dataRequest else { finish(nil); return }
        do {
            let bytes = try reader.read(offset: job.range.offset, count: job.range.nextCount)
            try job.range.accept(bytes.count)
            guard !job.request.isCancelled else { finish(nil); return }
            data.respond(with: bytes); job.served += UInt64(bytes.count)
            if job.range.complete { finish(nil) }
        } catch { finish(error) }
    }
}
