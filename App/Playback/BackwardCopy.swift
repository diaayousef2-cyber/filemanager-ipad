import AVFoundation
import FileManagerCore

/// A stretch of a video's pictures in the opposite order, compressed again and held in memory: what a loop plays on
/// its way back. Playing it is ordinary forward playback, so it is as smooth as the file itself at every
/// speed, whatever its key frames. (Apple's player can also run a file backward, but between two key frames it
/// has to decode everything again for each picture.)
final class BackwardCopy: Sendable {
    let movie: MemoryMovie
    let pictures: BackwardPictures
    private let share: BackwardRoom.Share
    init(movie: MemoryMovie, pictures: BackwardPictures, share: BackwardRoom.Share) { self.movie = movie; self.pictures = pictures; self.share = share }
    func discard() { movie.empty(); share.release() }
}

/// The memory all backward copies in the app take together.
final class BackwardRoom: @unchecked Sendable {
    static let shared = BackwardRoom(bytes: DeviceBudget.bytes(96, 512))
    let bytes: Int
    private let lock = NSLock()
    private var used = 0
    init(bytes: Int) { self.bytes = bytes }

    /// Given back when nobody holds it any more: the player's last item too.
    final class Share: @unchecked Sendable {
        private let room: BackwardRoom
        private var bytes: Int   // guarded by room.lock
        fileprivate init(room: BackwardRoom, bytes: Int) { self.room = room; self.bytes = bytes }
        private var released = false       // guarded by room.lock
        /// AVAssetWriter's bit rate is a target, not a promise. Charge actual retained
        /// fragments before accepting them, or refuse the copy without crossing the pool.
        func accommodate(_ requested: Int) -> Bool {
            room.lock.withLock {
                guard !released, requested >= 0 else { return false }
                guard requested > bytes else { return true }
                let extra = requested - bytes
                guard extra <= room.bytes - room.used else { return false }
                room.used += extra; bytes = requested
                return true
            }
        }
        func trim(to count: Int) {
            room.lock.withLock {
                guard !released, count >= 0, count < bytes else { return }
                room.used -= bytes - count; bytes = count
            }
        }
        fileprivate func release() {
            room.lock.withLock {
                guard !released else { return }
                released = true; room.used -= bytes
            }
        }
        deinit { release() }
    }
    func take(_ bytes: Int) -> Share? {
        lock.withLock {
            guard bytes > 0, bytes <= self.bytes - used else { return nil }
            used += bytes
            return Share(room: self, bytes: bytes)
        }
    }
}

/// Makes backward copies, one at a time in the whole app: decoded in windows from the end, written to memory only.
enum BackwardMaker {
    /// Other copies hold the memory just now.
    struct Crowded: Error {}
    private static let gate = ThumbnailAdmission(bytes: 1, jobs: 1)
    /// Decoded pictures held at any moment.
    private static let decoded = DeviceBudget.bytes(64, 384)

    static func make(_ asset: AVURLAsset, from: Double, to: Double, room: BackwardRoom = .shared) async throws -> BackwardCopy {
        try await gate.run(ticket: UUID(), bytes: 1, urgent: true) { try await build(asset, from: from, to: to, room: room) }
    }

    private static func build(_ asset: AVURLAsset, from: Double, to: Double, room: BackwardRoom) async throws -> BackwardCopy {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw FMError.invalidData }
        let (size, rate, formats, scale) = try await track.load(.naturalSize, .nominalFrameRate, .formatDescriptions, .naturalTimeScale)
        // The size it is shown at, turned as it is stored: the copy stands beside the original in one track.
        guard let plan = BackwardPlan(seconds: to - from, width: abs(size.width), height: abs(size.height), fps: Double(rate), room: room.bytes) else { throw FMError.tooLarge }
        guard let share = room.take(plan.bytes) else { throw Crowded() }
        let stored = formats.first.map(CMVideoFormatDescriptionGetDimensions)
        let hdr = formats.first.map(isHDR) ?? false
        let width = Int(stored?.width ?? Int32(plan.width)), height = Int(stored?.height ?? Int32(plan.height))
        guard let count = BackwardPlan.decodedFrames(width: width, height: height, hdr: hdr, room: decoded),
              var windows = BackwardWindows(from: from, to: to, fps: Double(rate), room: count) else { throw FMError.tooLarge }

        let writer = try BackwardWriter(plan: plan, fps: FrameMath.fps(Double(rate)), hdr: hdr, scale: scale, share: share)
        defer { writer.cancel() }
        while let window = windows.next {
            try Task.checkCancellation()
            var read = try await pictures(of: track, in: asset, window: window, room: windows.room, hdr: hdr)
            for place in windows.took(read.times, dropped: read.dropped) {
                guard let picture = read.pictures[place.picture] else { throw FMError.invalidData }
                try await writer.append(picture, at: place.at)
                read.pictures[place.picture] = nil
            }
            try writer.checkBudget()
        }
        guard let order = windows.pictures else { throw FMError.invalidData }
        // One or two pictures: there is no way back to show, only the knowledge of that.
        let movie = windows.length > 0 ? try await writer.finish(length: windows.length) : Data()
        share.trim(to: movie.count)
        return BackwardCopy(movie: MemoryMovie(movie), pictures: order, share: share)
    }

    private static func isHDR(_ format: CMFormatDescription) -> Bool {
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        return transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String || transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
    }

    /// The pictures that begin in `window`, decoded: the latest `room` of them.
    private static func pictures(of track: AVAssetTrack, in asset: AVAsset, window: Range<Int64>, room: Int, hdr: Bool) async throws -> (times: [Int64], pictures: [CVReadOnlyPixelBuffer?], dropped: Bool) {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: time(window.lowerBound), end: time(window.upperBound))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()])
        guard reader.canAdd(output) else { throw FMError.unsupported("This video cannot be read backward.") }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        var times: [Int64] = [], pictures: [CVReadOnlyPixelBuffer?] = [], dropped = false
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            let shown = CMTimeConvertScale(sample.presentationTimeStamp, timescale: LoopTimeline.timescale, method: .roundHalfAwayFromZero)
            guard shown.isNumeric, window.contains(shown.value), shown.value > times.last ?? .min,
                  case let .pixelBuffer(picture) = sample.content else { continue }
            if times.count == room { times.removeFirst(); pictures.removeFirst(); dropped = true }
            times.append(shown.value); pictures.append(picture)
        }
        guard reader.status == .completed else { throw reader.error ?? FMError.invalidData }
        return (times, pictures, dropped)
    }

    static func time(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: LoopTimeline.timescale) }
}

/// Compresses pictures into an MP4 in memory. Apple's writer hands over fragments; they become one plain movie,
/// which every part of the player can cut and seek.
private final class BackwardWriter {
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let pieces: MoviePieces
    func checkBudget() throws { try pieces.checkBudget() }

    init(plan: BackwardPlan, fps: Double, hdr: Bool, scale: CMTimeScale, share: BackwardRoom.Share) throws {
        pieces = MoviePieces(share)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        self.writer = writer
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        writer.initialSegmentStartTime = .zero
        writer.delegate = pieces
        func settings(_ codec: AVVideoCodecType) -> [String: Any] {
            // No color of its own: the pictures carry the original's, or none like it.
            [AVVideoCodecKey: codec, AVVideoWidthKey: plan.width, AVVideoHeightKey: plan.height, AVVideoScalingModeKey: AVVideoScalingModeResize,
             AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: plan.bitRate, AVVideoExpectedSourceFrameRateKey: fps,
                                               AVVideoMaxKeyFrameIntervalDurationKey: 1, AVVideoAllowFrameReorderingKey: false] as [String: Any]]
        }
        // The HEVC encoder refuses very small pictures.
        let codecs: [AVVideoCodecType] = hdr ? [.hevc] : min(plan.width, plan.height) < 160 ? [.h264] : [.hevc, .h264]
        guard let codec = codecs.first(where: { writer.canApply(outputSettings: settings($0), forMediaType: .video) }) else {
            throw FMError.unsupported("This iPad cannot compress this video.")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings(codec))
        // The original's own clock, so its times stay exact.
        input.mediaTimeScale = (600...240_000).contains(scale) ? scale : 90_000
        guard writer.canAdd(input) else { throw FMError.unsupported("This iPad cannot compress this video.") }
        receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
    }

    /// Waits while the encoder is busy.
    func append(_ picture: CVReadOnlyPixelBuffer, at ticks: Int64) async throws {
        try await receiver.append(picture, with: BackwardMaker.time(ticks))
    }

    /// The whole movie. Its last picture stays a moment longer, so no rounding cuts into it.
    func finish(length: Int64) async throws -> Data {
        receiver.finish()
        writer.endSession(atSourceTime: BackwardMaker.time(length + Int64(LoopTimeline.timescale) / 100))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FMError.invalidData }
        try Task.checkCancellation()
        return try pieces.movie()
    }

    func cancel() { if writer.status == .writing { writer.cancelWriting() } }
}

/// The writer's fragments as they come.
private final class MoviePieces: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Data] = []
    private var total = 0
    private let share: BackwardRoom.Share
    private var overBudget = false
    init(_ share: BackwardRoom.Share) { self.share = share }
    func checkBudget() throws { if lock.withLock({ overBudget }) { throw FMError.tooLarge } }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType) {
        lock.withLock {
            guard !overBudget else { return }
            let (count, overflow) = total.addingReportingOverflow(segmentData.count)
            guard !overflow, share.accommodate(count) else {
                overBudget = true; list.removeAll(); return
            }
            list.append(segmentData); total = count
        }
    }

    /// Joined into a plain MP4. The muxer reads twice; the second time each fragment is let go once it is read,
    /// so the movie is not held twice.
    func movie() throws -> Data {
        try checkBudget()
        var opened = 0
        let muxer = MP4Muxer(inputs: [MP4Muxer.Input(kinds: [.video]) { [self] in
            opened += 1
            return FragmentSampleSource(Reader(self, lettingGo: opened > 1))
        }])
        let summary = try muxer.prepare(), reader = try muxer.reader()
        guard let length = Int(exactly: summary.length), length > 0, share.accommodate(length) else { throw FMError.tooLarge }
        var movie = Data(); movie.reserveCapacity(length)
        while true {
            try Task.checkCancellation()
            let piece = try reader.read(1_048_576)
            if piece.isEmpty { break }
            movie.append(piece)
        }
        guard movie.count == length else { throw FMError.invalidData }
        return movie
    }

    private final class Reader: MediaByteSource {
        private let pieces: MoviePieces, lettingGo: Bool
        private var index = 0, at = 0
        init(_ pieces: MoviePieces, lettingGo: Bool) { self.pieces = pieces; self.lettingGo = lettingGo }
        func read(_ count: Int) throws -> Data {
            pieces.lock.withLock {
                var result = Data()
                while result.count < count, index < pieces.list.count {
                    let piece = pieces.list[index], take = min(count - result.count, piece.count - at), from = piece.startIndex + at
                    result.append(piece[from..<(from + take)]); at += take
                    if at == piece.count { if lettingGo { pieces.list[index] = Data() }; index += 1; at = 0 }
                }
                return result
            }
        }
    }
}
