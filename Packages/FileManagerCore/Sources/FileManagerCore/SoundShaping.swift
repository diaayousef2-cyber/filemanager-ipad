import Foundation

/// How sound is changed while it plays. Files are never touched.
public enum SoundProfile: String, Codable, CaseIterable, Sendable {
    case standard
    /// Speech in front: less rumble, more of the range voices live in.
    case voices
    /// For late hours: loud parts held back, quiet ones raised, little bass.
    case night
    case bass
    public var title: String {
        switch self { case .standard: return "Standard"; case .voices: return "Clear Voices"; case .night: return "Night"; case .bass: return "More Bass" }
    }
    public var symbol: String {
        switch self { case .standard: return "speaker.wave.2"; case .voices: return "person.wave.2"; case .night: return "moon.stars"; case .bass: return "speaker.wave.3" }
    }
}

public struct SoundSettings: Codable, Hashable, Sendable {
    /// Extra volume in decibels, for recordings that are too quiet.
    public static let boosts = [0.0, 3, 6, 9, 12]
    public var profile: SoundProfile
    public var boost: Double
    public init(profile: SoundProfile = .standard, boost: Double = 0) {
        self.profile = profile; self.boost = boost.isFinite ? min(12, max(0, boost)) : 0
    }
    /// Nothing to do: the player's own sound path stays untouched.
    public var neutral: Bool { profile == .standard && boost == 0 }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(profile: (try? values.decode(SoundProfile.self, forKey: .profile)) ?? .standard, boost: (try? values.decode(Double.self, forKey: .boost)) ?? 0)
    }

    struct Band { enum Shape { case lowShelf, highShelf, peak, highPass }; let shape: Shape; let frequency: Double; let gain: Double; let width: Double }
    var bands: [Band] {
        switch profile {
        case .standard: return []
        case .voices: return [Band(shape: .highPass, frequency: 90, gain: 0, width: 0.7), Band(shape: .peak, frequency: 250, gain: -2, width: 0.9),
                              Band(shape: .peak, frequency: 2_600, gain: 5, width: 0.8), Band(shape: .highShelf, frequency: 9_000, gain: -2, width: 0.7)]
        case .night: return [Band(shape: .lowShelf, frequency: 140, gain: -9, width: 0.7), Band(shape: .peak, frequency: 2_200, gain: 3, width: 0.8)]
        case .bass: return [Band(shape: .lowShelf, frequency: 110, gain: 7, width: 0.7)]
        }
    }
    /// How much the profile raises or lowers one frequency, in decibels, without the boost: what a
    /// player with a plain equalizer (VLC) is set to.
    public func gain(at frequency: Double, sampleRate: Double = 48_000) -> Double {
        bands.reduce(0) { $0 + Biquad($1, sampleRate: sampleRate).decibels(at: frequency, sampleRate: sampleRate) }
    }
}

/// One second-order filter section (Audio EQ Cookbook).
struct Biquad: Sendable {
    let b0, b1, b2, a1, a2: Double
    init(_ band: SoundSettings.Band, sampleRate: Double) {
        let w = 2 * Double.pi * min(band.frequency, sampleRate * 0.45) / sampleRate, c = cos(w), s = sin(w)
        let a = pow(10, band.gain / 40), alpha = s / (2 * band.width), root = 2 * a.squareRoot() * alpha
        let n: (Double, Double, Double), d: (Double, Double, Double)
        switch band.shape {
        case .peak: n = (1 + alpha * a, -2 * c, 1 - alpha * a); d = (1 + alpha / a, -2 * c, 1 - alpha / a)
        case .highPass: n = ((1 + c) / 2, -(1 + c), (1 + c) / 2); d = (1 + alpha, -2 * c, 1 - alpha)
        case .lowShelf:
            n = (a * ((a + 1) - (a - 1) * c + root), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - root))
            d = ((a + 1) + (a - 1) * c + root, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - root)
        case .highShelf:
            n = (a * ((a + 1) + (a - 1) * c + root), -2 * a * ((a - 1) + (a + 1) * c), a * ((a + 1) + (a - 1) * c - root))
            d = ((a + 1) - (a - 1) * c + root, 2 * ((a - 1) - (a + 1) * c), (a + 1) - (a - 1) * c - root)
        }
        b0 = n.0 / d.0; b1 = n.1 / d.0; b2 = n.2 / d.0; a1 = d.1 / d.0; a2 = d.2 / d.0
    }
    func decibels(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        func power(_ x: Double, _ y: Double, _ z: Double) -> Double {
            let re = x + y * cos(w) + z * cos(2 * w), im = y * sin(w) + z * sin(2 * w)
            return re * re + im * im
        }
        return 10 * log10(max(1e-12, power(b0, b1, b2)) / max(1e-12, power(1, a1, a2)))
    }
}

/// Applies `SoundSettings` to sound as it plays. Runs on the audio thread: it allocates nothing
/// after it is made, and its output never goes past full scale whatever comes in.
public struct SoundShaper: @unchecked Sendable {
    public static let channelLimit = 8
    private let sections: [Biquad]
    /// Two values per section and channel.
    private var memory: [Double]
    private let boost: Float
    private let compresses: Bool
    private var envelope: Float = 0
    private let attack: Float
    private let release: Float

    public init(_ settings: SoundSettings, sampleRate: Double) {
        let rate = sampleRate.isFinite && sampleRate >= 8_000 ? sampleRate : 48_000
        sections = settings.bands.map { Biquad($0, sampleRate: rate) }
        memory = [Double](repeating: 0, count: max(1, sections.count * 2 * Self.channelLimit))
        compresses = settings.profile == .night
        // The compressor evens the level out at a lower loudness; this brings speech back up.
        boost = Float(pow(10, (settings.boost + (compresses ? 7 : 0)) / 20))
        attack = Float(1 - exp(-1 / (0.006 * rate))); release = Float(1 - exp(-1 / (0.35 * rate)))
    }

    /// Changes `frames` samples of every channel in place. `stride` is the distance between two
    /// samples of a channel (interleaved sound). Returns the loudest sample.
    public mutating func process(_ channels: [UnsafeMutablePointer<Float>], frames: Int, stride: Int = 1) -> Float {
        channels.withUnsafeBufferPointer { process($0, frames: frames, stride: stride) }
    }
    public mutating func process(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frames: Int, stride: Int = 1) -> Float {
        let count = min(channels.count, Self.channelLimit)
        guard count > 0, frames > 0, stride > 0 else { return 0 }
        for (index, section) in sections.enumerated() {
            for channel in 0..<count {
                let slot = (index * Self.channelLimit + channel) * 2, samples = channels[channel]
                var z1 = memory[slot], z2 = memory[slot + 1]
                for frame in 0..<frames {
                    let raw = Double(samples[frame * stride]), x = raw.isFinite ? raw : 0, y = section.b0 * x + z1
                    z1 = section.b1 * x - section.a1 * y + z2; z2 = section.b2 * x - section.a2 * y
                    samples[frame * stride] = Float(y)
                }
                // A tail below hearing would otherwise be computed (slowly) forever.
                memory[slot] = abs(z1) < 1e-15 ? 0 : z1; memory[slot + 1] = abs(z2) < 1e-15 ? 0 : z2
            }
        }
        var loudest: Float = 0
        for frame in 0..<frames {
            var level: Float = 0
            for channel in 0..<count { let value = abs(channels[channel][frame * stride]); if value > level { level = value } }
            if !level.isFinite { level = 1 }
            var gain = boost
            if compresses {
                envelope += (level - envelope) * (level > envelope ? attack : release)
                // Above -30 dB, four times louder in is only a little louder out.
                if envelope > 0.0316 { gain *= pow(envelope / 0.0316, -0.7) }
            }
            for channel in 0..<count {
                let out = Self.limited(channels[channel][frame * stride] * gain)
                channels[channel][frame * stride] = out
                if abs(out) > loudest { loudest = abs(out) }
            }
        }
        return loudest
    }

    /// Straight up to 0.8, then bends towards full scale without ever reaching it.
    static func limited(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        let size = abs(value)
        guard size > 0.8 else { return value }
        // The same soft knee as over/(1+over), finite even for Float.max.
        let bent: Float = 0.8 + 0.199 * (1 - 0.2 / (size - 0.6))
        return value < 0 ? -bent : bent
    }
}
