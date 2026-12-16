import SwiftUI
import AVFoundation

/// Peak levels of an audio file, decoded once in the background at a low sample rate and
/// kept in memory (64 files at most, released on memory pressure). Never written to disk.
actor Waveform {
    static let shared = Waveform()
    static let bins = 480
    private var cache: [String: [Float]] = [:]
    private var order: [String] = []
    private var running: [String: Task<[Float], Never>] = [:]

    init() {
        Task { await self.observeMemory() }
    }
    private func observeMemory() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.clear() }
        }
    }
    func clear() { cache = [:]; order = [] }

    func peaks(for key: String, asset: AVURLAsset) async -> [Float] {
        if let cached = cache[key] { return cached }
        if let task = running[key] { return await task.value }
        let task = Task.detached(priority: .utility) { await Self.read(asset) }
        running[key] = task
        let result = await task.value
        running[key] = nil
        if !result.isEmpty {
            cache[key] = result; order.append(key)
            if order.count > 64 { cache[order.removeFirst()] = nil }
        }
        return result
    }

    private static func read(_ asset: AVURLAsset) async -> [Float] {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0, duration <= 4 * 3600,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let rate = 4_000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        let total = max(1, duration * rate), perBin = total / Double(bins)
        var peaks = [Float](repeating: 0, count: bins)
        var index = 0.0
        var samples: [Int16] = []
        while reader.status == .reading, let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return [] }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            // Copy out: a block buffer need not be contiguous, so its first pointer may not
            // cover all of it.
            let length = CMBlockBufferGetDataLength(block)
            guard length >= 2 else { continue }
            if samples.count < length / 2 { samples = [Int16](repeating: 0, count: length / 2) }
            let copied = samples.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length / 2 * 2, destination: $0.baseAddress!) }
            guard copied == kCMBlockBufferNoErr else { continue }
            for offset in 0..<(length / 2) {
                let bin = min(bins - 1, Int(index / perBin))
                let value = Float(abs(Int32(samples[offset]))) / 32768
                if value > peaks[bin] { peaks[bin] = value }
                index += 1
            }
        }
        guard reader.status == .completed || index > 0 else { return [] }
        let top = max(0.05, peaks.max() ?? 1)
        return peaks.map { min(1, $0 / top) }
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
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(rect.midX <= played ? Color.indigo : Color.white.opacity(0.3)))
            }
        }
        .accessibilityHidden(true)
    }
}
