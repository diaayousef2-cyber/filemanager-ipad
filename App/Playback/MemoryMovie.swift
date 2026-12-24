import AVFoundation

/// An MP4 held in memory, for Apple's decoder to read: a clip that was a transport stream, or a video's
/// backward copy.
final class MemoryMovie: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    private let queue = DispatchQueue(label: "FileManager.memory-movie", qos: .userInitiated)
    /// Only touched on `queue` (the loader asks there).
    private var data: Data

    init(_ data: Data) {
        self.data = data
        asset = AVURLAsset(url: URL(string: "fm-memory://local/" + UUID().uuidString + ".mp4")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    /// The same movie for a new player (the system's media services started again).
    func again() -> MemoryMovie { MemoryMovie(queue.sync { data }) }
    /// Nothing of it stays in memory, whoever still holds it.
    func empty() { queue.async { self.data = Data() } }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = AVFileType.mp4.rawValue; info.contentLength = Int64(data.count); info.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            let start = min(data.count, max(0, Int(wanted.currentOffset)))
            let end = wanted.requestsAllDataToEndOfResource ? data.count : min(data.count, max(start, Int(wanted.requestedOffset) + wanted.requestedLength))
            // In pieces: a copy of a whole long movie at once would double what it takes.
            var at = start
            while at < end, !request.isCancelled {
                let next = min(end, at + 4 * 1_048_576)
                wanted.respond(with: data.subdata(in: at..<next)); at = next
            }
        }
        request.finishLoading()
        return true
    }
}
