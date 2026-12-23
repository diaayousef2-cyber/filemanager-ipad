import AVFoundation
import FileManagerCore

/// The sound of one short clip, decoded with its edits applied, for a repeat that must not play the
/// encoder's padding at every turn. In memory only; not a second player.
enum ShortLoopAudio {
    /// Everything from the clip's start to `length`. Where there is no sound (it starts late or
    /// ends early) there is silence, so the picture and the sound keep their places.
    static func read(asset: AVURLAsset, length: Double) async throws -> RepeatMovie.PCM? {
        guard length.isFinite, length > 0, length <= RepeatMovie.longest + 1, !Task.isCancelled,
              try await !asset.load(.hasProtectedContent) else { return nil }
        // A second language must not disappear from the choices.
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first,
              let description = try await track.load(.formatDescriptions).first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee, stream.mSampleRate.isFinite else { return nil }
        // More channels than two are mixed down, odd or very high rates converted.
        let whole = stream.mSampleRate.rounded() == stream.mSampleRate && (8_000...48_000).contains(stream.mSampleRate)
        let rate = whole ? Int(stream.mSampleRate) : 48_000, channels = stream.mChannelsPerFrame == 1 ? 1 : 2, stride = channels * 2
        let range = try await track.load(.timeRange)
        guard range.start.seconds.isFinite, range.duration.seconds.isFinite, range.start.seconds < length else { return nil }
        let frames = Int(ceil(length * Double(rate)))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: length, preferredTimescale: 1_000_000_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: channels, AVSampleRateKey: rate
        ])
        guard reader.canAdd(output) else { return nil }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        // Silence to begin with; every packet goes to its own place.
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
                guard index.isNumeric, abs(index.seconds) <= RepeatMovie.longest + 2, n > 0, n <= rate * 4,
                      CMBlockBufferGetDataLength(data) == n * stride else { return false }
                let start = Int(index.value), end = start + n
                let lo = max(0, start), hi = min(frames, end)
                guard hi > lo else { return true } // priming or padding outside the presentation
                let ok = bytes.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(data, atOffset: (lo - start) * stride, dataLength: (hi - lo) * stride,
                                               destination: raw.baseAddress!.advanced(by: lo * stride)) == kCMBlockBufferNoErr
                }
                if ok { filled += hi - lo }; return ok
            }
            guard complete else { return nil }
        }
        // Read to its end, and as much of it as the track promises: a damaged track must not turn
        // into silence unnoticed.
        let promised = min(length, range.end.seconds) - max(0, range.start.seconds)
        guard !Task.isCancelled, reader.status == .completed, filled > 0,
              Double(filled) >= promised * Double(rate) * 0.95 - Double(rate) * 0.05 else { return nil }
        return RepeatMovie.PCM(bytes: bytes, rate: rate, channels: channels)
    }
}
