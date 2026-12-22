import AVFoundation
import FileManagerCore

/// Edit-applied PCM for one audible pass, not a second audio player or a cache on disk.
/// An unsupported timeline falls back to the original media with its audio intact.
enum ShortLoopAudio {
    static func read(asset: AVURLAsset, length: Double) async throws -> RepeatMovie.PCM? {
        guard length.isFinite, length > 0, length <= 3, !Task.isCancelled,
              try await !asset.load(.hasProtectedContent) else { return nil }
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first else { return nil }
        let descriptions = try await track.load(.formatDescriptions)
        guard descriptions.count == 1, let description = descriptions.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              (1...2).contains(stream.mChannelsPerFrame), (8_000...48_000).contains(stream.mSampleRate),
              stream.mSampleRate.rounded() == stream.mSampleRate else { return nil }
        let rate = Int(stream.mSampleRate), channels = Int(stream.mChannelsPerFrame), stride = channels * 2
        let range = try await track.load(.timeRange)
        // Do not fill a truncated output with silence, move a deliberately delayed
        // track, drop an audible tail, or downmix multichannel audio.
        guard range.start.seconds.isFinite, range.end.seconds.isFinite,
              abs(range.start.seconds) <= 0.001, abs(range.end.seconds - length) <= 0.001 else { return nil }
        let frames = Int(ceil(length * Double(rate)))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 1_000_000_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: channels, AVSampleRateKey: rate
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var bytes = Data(count: frames * stride), filled = 0
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            let complete = sample.withUnsafeSampleBuffer { buffer -> Bool in
                guard let data = CMSampleBufferGetDataBuffer(buffer),
                      let format = CMSampleBufferGetFormatDescription(buffer),
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBytesPerFrame == UInt32(stride),
                      asbd.mChannelsPerFrame == UInt32(channels), asbd.mSampleRate == Double(rate),
                      asbd.mBitsPerChannel == 16 else { return false }
                let n = CMSampleBufferGetNumSamples(buffer), pts = CMSampleBufferGetPresentationTimeStamp(buffer)
                let index = CMTimeConvertScale(pts, timescale: Int32(rate), method: .roundHalfAwayFromZero)
                guard index.isNumeric, abs(index.seconds) <= 4, n > 0, n <= rate * 4,
                      CMBlockBufferGetDataLength(data) == n * stride else { return false }
                let start = Int(index.value), end = start + n
                let lo = max(0, start), hi = min(frames, end)
                guard hi > lo else { return true } // legitimate priming/padding outside the presentation
                guard lo == filled else { return false }
                let ok = bytes.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(data, atOffset: (lo - start) * stride, dataLength: (hi - lo) * stride,
                                               destination: raw.baseAddress!.advanced(by: lo * stride)) == kCMBlockBufferNoErr
                }
                if ok { filled = hi }; return ok
            }
            guard complete else { return nil }
        }
        guard !Task.isCancelled, reader.status == .completed, filled > 0,
              frames - filled <= 1 else { return nil }
        return RepeatMovie.PCM(bytes: bytes, rate: rate, channels: channels)
    }
}
