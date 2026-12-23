import AVFoundation
import MediaToolbox
import Synchronization
import FileManagerCore

/// The loudest sample of the last moments, written by the audio thread and read by whoever draws
/// it. No lock: a reader may miss a buffer, never wait for one.
final class SoundMeter: Sendable {
    private let peak = Atomic<UInt32>(0)
    /// Audio thread: keeps the loudest sample until it is read.
    func add(_ value: Float) {
        let known = Float(bitPattern: peak.load(ordering: .relaxed))
        if value > known { peak.store(value.bitPattern, ordering: .relaxed) }
    }
    /// The loudest sample (0…1) since the last call.
    func take() -> Float { Float(bitPattern: peak.exchange(0, ordering: .relaxed)) }
}

/// Sound shaping for Apple's decoder: a tap in the item's audio mix that runs `SoundShaper` on each
/// buffer and measures its level. Items without either play without a tap at all.
enum SoundTap {
    /// One running tap, owned by the media system until it finalizes it. The audio thread alone
    /// touches `shaper` between prepare and unprepare.
    private final class Processor: @unchecked Sendable {
        let settings: SoundSettings
        let meter: SoundMeter
        var shaper: SoundShaper?
        var format = AudioStreamBasicDescription()
        let pointers: UnsafeMutableBufferPointer<UnsafeMutablePointer<Float>>
        init(_ settings: SoundSettings, meter: SoundMeter) {
            self.settings = settings; self.meter = meter
            pointers = .allocate(capacity: SoundShaper.channelLimit)
        }
        deinit { pointers.deallocate() }

        func prepare(_ format: AudioStreamBasicDescription) {
            self.format = format
            let float = format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
            shaper = float ? SoundShaper(settings, sampleRate: format.mSampleRate) : nil
        }

        func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
            guard shaper != nil, frames > 0 else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            var count = 0, stride = 1
            if format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
                for buffer in buffers where count < SoundShaper.channelLimit {
                    guard let data = buffer.mData, Int(buffer.mDataByteSize) >= frames * 4 else { return }
                    pointers.initializeElement(at: count, to: data.assumingMemoryBound(to: Float.self)); count += 1
                }
            } else if let buffer = buffers.first, let data = buffer.mData {
                stride = Int(buffer.mNumberChannels); count = min(stride, SoundShaper.channelLimit)
                guard count > 0, Int(buffer.mDataByteSize) >= frames * stride * 4 else { return }
                for channel in 0..<count { pointers.initializeElement(at: channel, to: data.assumingMemoryBound(to: Float.self) + channel) }
            }
            guard count > 0 else { return }
            meter.add(shaper?.process(UnsafeBufferPointer(rebasing: pointers[..<count]), frames: frames, stride: stride) ?? 0)
        }
    }

    /// The mix for every sound track of `asset`, or nil when it has none (or a saved stream, whose
    /// tracks are not known to AVFoundation beforehand).
    static func mix(for asset: AVAsset, settings: SoundSettings, meter: SoundMeter) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.prefix(16).compactMap { track in
            guard let tap = tap(Processor(settings, meter: meter)) else { return nil }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.audioTapProcessor = tap
            return parameters
        }
        return mix.inputParameters.isEmpty ? nil : mix
    }

    private static func tap(_ processor: Processor) -> MTAudioProcessingTap? {
        let owned = Unmanaged.passRetained(processor)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: owned.toOpaque(),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<Processor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in Unmanaged<Processor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee) },
            unprepare: { tap in Unmanaged<Processor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().shaper = nil },
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else { return }
                Unmanaged<Processor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().process(buffers, frames: framesOut.pointee)
            })
        let made = create { MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, $0) }
        // Never made: nobody will finalize it.
        guard let made else { owned.release(); return nil }
        return made
    }

    // The created tap is imported as an object by some SDKs and as an unmanaged reference by others:
    // the function itself picks the one of these two that fits.
    private static func create(_ body: (UnsafeMutablePointer<MTAudioProcessingTap?>) -> OSStatus) -> MTAudioProcessingTap? {
        var tap: MTAudioProcessingTap?
        return body(&tap) == noErr ? tap : nil
    }
    private static func create(_ body: (UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>) -> OSStatus) -> MTAudioProcessingTap? {
        var tap: Unmanaged<MTAudioProcessingTap>?
        return body(&tap) == noErr ? tap?.takeRetainedValue() : nil
    }
}
