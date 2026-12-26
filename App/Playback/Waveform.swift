import SwiftUI
import AVFoundation
import FileManagerCore

/// Peak levels of an audio file, decoded once in the background at a low sample rate and
/// kept in memory (64 files at most, released on memory pressure). Never written to disk.
@MainActor final class Waveform {
    static let shared = Waveform(observeMemory: true)
    nonisolated static let bins = 480
    private var cache: [String: [Float]] = [:]
    private var order: [String] = []
    private var generation: UInt64 = 0
    private let jobs = SharedJobs<[Float]>()
    // One whole-track decoder at a time, independent of the critical video
    // thumbnail gate. Closing a window releases only that consumer's lease.
    private let slots = ThumbnailAdmission(bytes: 1, jobs: 1)
    private var memoryTask: Task<Void, Never>?

    init(observeMemory: Bool = false) {
        if observeMemory {
            memoryTask = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                    guard !Task.isCancelled, let self else { return }
                    self.clear()
                }
            }
        }
    }
    deinit { memoryTask?.cancel() }
    func clear() {
        generation &+= 1; jobs.cancelAll(); cache.removeAll(); order.removeAll()
    }

    func peaks(for key: String, asset: AVURLAsset) async -> [Float] {
        await peaks(for: key) {
            let task = Task.detached(priority: .utility) { await Self.read(asset) }
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
    }

    /// Separate admission from decoding so failures, shared leases and a
    /// private purge during an in-flight read can be verified deterministically.
    func peaks(for key: String, decode: @escaping @Sendable () async -> [Float]) async -> [Float] {
        guard !Task.isCancelled else { return [] }
        if let cached = cache[key] { return cached }
        let epoch = generation
        return await jobs.value(key, urgent: false) { [weak self] in
            guard let self, self.generation == epoch else { return nil }
            let result = try? await self.slots.run(ticket: UUID(), bytes: 1, urgent: false) { await decode() }
            guard let result, !result.isEmpty, !Task.isCancelled, self.generation == epoch else { return nil }
            self.cache[key] = result; self.order.append(key)
            if self.order.count > 64 { self.cache[self.order.removeFirst()] = nil }
            return result
        } ?? []
    }

    nonisolated private static func read(_ asset: AVURLAsset) async -> [Float] {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0, duration <= 4 * 3600,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        // The lowest the system converts to. Below it, it does not report an error but stops the app.
        let rate = 8_000
        guard var envelope = WaveformEnvelope(duration: duration, sampleRate: rate, bins: bins) else { return [] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        guard reader.canAdd(output), !Task.isCancelled else { return [] }
        let provider = reader.outputProvider(for: output)
        do { try reader.start() } catch { return [] }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var samples = [Int16](repeating: 0, count: 16_384) // hard 32 KiB upper bound at every input packet size
        do {
            while let sample = try await provider.next() {
                try Task.checkCancellation()
                let ok = sample.withUnsafeSampleBuffer { buffer -> Bool in
                    guard let block = CMSampleBufferGetDataBuffer(buffer) else { return true }
                    // Multi-segment blocks are not necessarily contiguous. Reuse the
                    // same small PCM scratch buffer and only consume samples present.
                    let count = CMBlockBufferGetDataLength(block) / 2
                    guard count > 0 else { return true }
                    var cursor = 0
                    while cursor < count {
                        guard !Task.isCancelled else { return false }
                        let n = min(samples.count, count - cursor)
                        let copied = samples.withUnsafeMutableBytes {
                            CMBlockBufferCopyDataBytes(block, atOffset: cursor * 2, dataLength: n * 2, destination: $0.baseAddress!)
                        }
                        guard copied == kCMBlockBufferNoErr else { return false }
                        samples.withUnsafeBufferPointer { envelope.append(UnsafeBufferPointer(rebasing: $0.prefix(n))) }
                        cursor += n
                    }
                    return true
                }
                guard ok else { return [] }
            }
        } catch { return [] }
        guard !Task.isCancelled, reader.status == .completed else { return [] }
        return envelope.normalized()
    }
}

/// Bars of the waveform; the played part in the accent color.
struct WaveformView: View {
    let peaks: [Float]
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty else { return }
            let count = min(peaks.count, max(1, Int(size.width / 3)))
            let step = Double(peaks.count) / Double(count)
            let width = size.width / CGFloat(count)
            let played = duration > 0 ? CGFloat(clock.seconds / duration) * size.width : 0
            for bar in 0..<count {
                var peak: Float = 0
                for index in Int(Double(bar) * step)..<min(peaks.count, Int(Double(bar + 1) * step) + 1) { peak = max(peak, peaks[index]) }
                let height = max(2, CGFloat(peak) * size.height)
                let rect = CGRect(x: CGFloat(bar) * width + 0.5, y: (size.height - height) / 2, width: max(1, width - 1), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(rect.midX <= played ? Design.accent : Color.white.opacity(0.3)))
            }
        }
        .accessibilityHidden(true)
    }
}
