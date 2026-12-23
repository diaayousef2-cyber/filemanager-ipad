import AVFoundation

/// An MP4 held in memory, for Apple's decoder to read (the sound of a clip that was a transport stream).
final class MemoryMovie: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    private let data: Data
    private let queue = DispatchQueue(label: "FileManager.memory-movie", qos: .userInitiated)

    init(_ data: Data) {
        self.data = data
        asset = AVURLAsset(url: URL(string: "fm-memory://local/" + UUID().uuidString + ".mp4")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = AVFileType.mp4.rawValue; info.contentLength = Int64(data.count); info.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            let start = min(data.count, max(0, Int(wanted.currentOffset)))
            let end = wanted.requestsAllDataToEndOfResource ? data.count : min(data.count, max(start, Int(wanted.requestedOffset) + wanted.requestedLength))
            if end > start { wanted.respond(with: data.subdata(in: start..<end)) }
        }
        request.finishLoading()
        return true
    }
}
