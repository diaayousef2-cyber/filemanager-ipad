import SwiftUI
import FileManagerCore

/// What an export makes: video, GIF or audio, and how. The last choice is remembered (the
/// compression you like stays chosen).
struct ExportChoice: Codable, Equatable {
    var format = ExportFormat.video
    var video = VideoExportSettings()
    var gif = GIFExportSettings()
    static let key = "exportChoice"
    static var remembered: ExportChoice {
        guard let data = UserDefaults.standard.data(forKey: key), let value = try? JSONDecoder().decode(ExportChoice.self, from: data) else { return ExportChoice() }
        return value
    }
    func remember() {
        guard self != Self.remembered, let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

/// The export settings of the editor and Clip Studio, with the size the result will have.
struct ExportOptionsSection: View {
    @Binding var choice: ExportChoice
    var formats: [ExportFormat] = ExportFormat.allCases
    /// Length of the result in seconds.
    let duration: Double
    /// Upright size of the picture before any downsizing (pixels), and the source frame rate.
    let sourceSize: CGSize
    var sourceFPS = 30.0
    var hasSound = true

    var body: some View {
        Section {
            if formats.count > 1 {
                Picker("Make", selection: $choice.format) { ForEach(formats, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
            }
            switch choice.format {
            case .video: video
            case .gif: gif
            case .audio: audioRate
            }
            HStack(spacing: Design.Space.m) {
                SymbolTile(symbol: choice.format == .video ? "film" : choice.format == .gif ? "photo.stack" : "waveform", tint: Design.Topic.storage.color, scale: 1.3)
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text("Estimated Size").font(.footnote).foregroundStyle(.secondary)
                    Text(estimate).font(.headline.monospacedDigit()).contentTransition(.numericText())
                }
            }
            .motion(Design.Motion.quick, value: estimate).motion(Design.Motion.quick, value: choice.format)
            .accessibilityElement(children: .combine)
        } footer: { Text(footer) }
        // A slider can change hundreds of times in one gesture. Persist the final choice
        // after a quiet interval (or on dismissal), never every tick.
        .task(id: choice) {
            do { try await Task.sleep(for: .milliseconds(500)); choice.remember() } catch {}
        }
        .onDisappear { choice.remember() }
    }

    // MARK: Video

    @ViewBuilder private var video: some View {
        Picker("Codec", selection: $choice.video.codec) { ForEach(VideoCodecChoice.allCases, id: \.self) { Text($0.title).tag($0) } }
        Picker("Quality", selection: Binding(get: { choice.video.customMbps == nil ? choice.video.quality.rawValue : "custom" }, set: { value in
            if let quality = VideoQuality(rawValue: value) { choice.video.quality = quality; choice.video.customMbps = nil }
            else { choice.video.customMbps = choice.video.customMbps ?? (Double(bitrate) / 1_000_000).rounded() }
        })) {
            ForEach(VideoQuality.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            Text("Custom Bit Rate").tag("custom")
        }
        if let mbps = choice.video.customMbps {
            ValueSlider("Bit Rate", value: Binding(get: { log2(max(0.25, mbps)) }, set: { choice.video.customMbps = (pow(2, $0) * 10).rounded() / 10 }), in: log2(0.25)...log2(80),
                        typing: TypedValue(range: 0.25...80, get: { mbps }, set: { choice.video.customMbps = $0 }),
                        format: { let value = pow(2, $0); return value.formatted(.number.precision(.fractionLength(value < 10 ? 1 : 0))) + " Mb/s" })
        }
        Picker("Resolution", selection: $choice.video.maxSide) {
            ForEach(sides, id: \.self) { side in Text(sideTitle(side)).tag(side) }
        }
        Picker("Frame Rate", selection: $choice.video.frameRate) {
            ForEach(ExportPlanning.frameRates.filter { ($0 ?? 0) <= max(sourceFPS.rounded(), 1) + 0.5 || $0 == nil }, id: \.self) { rate in
                Text(rate.map { "\(Int($0)) fps" } ?? "Original (\(ExportPlanning.frameRate(source: sourceFPS, chosen: nil).formatted(.number.precision(.fractionLength(0...3)))) fps)").tag(rate)
            }
        }
        if hasSound { audioRate }
    }

    private var audioRate: some View {
        Picker("Sound Quality", selection: $choice.video.audioKbps) {
            ForEach(ExportPlanning.audioRates, id: \.self) { Text("\($0) kb/s").tag($0) }
        }
    }

    /// Sizes not larger than the source (its own first).
    private var sides: [Double?] {
        let longest = Double(max(sourceSize.width, sourceSize.height))
        return ExportPlanning.videoSides.filter { side in side.map { longest <= 0 || $0 < longest } ?? true }
    }
    private func sideTitle(_ side: Double?) -> String {
        let size = ExportPlanning.size(width: Double(sourceSize.width), height: Double(sourceSize.height), maxSide: side)
        let name = side == nil ? "Original" : (side! >= 3840 ? "4K" : side! >= 2560 ? "1440p" : side! >= 1920 ? "1080p" : side! >= 1280 ? "720p" : side! >= 960 ? "540p" : side! >= 720 ? "480p" : "360p")
        return sourceSize.width > 0 ? "\(name) · \(size.width)×\(size.height)" : name
    }

    // MARK: GIF

    @ViewBuilder private var gif: some View {
        Picker("Size", selection: $choice.gif.maxSide) { ForEach(ExportPlanning.gifSides, id: \.self) { Text("\(Int($0)) px").tag($0) } }
        Picker("Frame Rate", selection: $choice.gif.frameRate) { ForEach(ExportPlanning.gifRates, id: \.self) { Text("\(Int($0)) fps").tag($0) } }
        Picker("Speed", selection: $choice.gif.speed) { ForEach([0.5, 0.75, 1, 1.25, 1.5, 2, 3], id: \.self) { Text(PlaybackSpeed.label($0)).tag($0) } }
        Picker("Repeats", selection: $choice.gif.loops) {
            Text("Forever").tag(0); Text("Once").tag(1)
            ForEach([2, 3, 5, 10], id: \.self) { Text("\($0) times").tag($0) }
        }
        SettingToggle("Boomerang", detail: "Forward, then back", symbol: "arrow.left.arrow.right", isOn: $choice.gif.boomerang)
        Picker("Compression", selection: $choice.gif.compression) { ForEach(GIFCompression.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented)
    }

    // MARK: Estimate

    private var bitrate: Int {
        let size = ExportPlanning.size(width: Double(sourceSize.width), height: Double(sourceSize.height), maxSide: choice.video.maxSide)
        return ExportPlanning.videoBitrate(width: size.width, height: size.height, fps: ExportPlanning.frameRate(source: sourceFPS, chosen: choice.video.frameRate), settings: choice.video)
    }
    private var estimate: String {
        guard duration > 0 else { return "–" }
        let bytes: Int64
        switch choice.format {
        case .video: bytes = ExportPlanning.videoBytes(duration: duration, videoBitrate: sourceSize.width > 0 ? bitrate : 0, audioKbps: hasSound ? choice.video.audioKbps : nil)
        case .audio: bytes = ExportPlanning.videoBytes(duration: duration, videoBitrate: 0, audioKbps: choice.video.audioKbps)
        case .gif:
            let size = ExportPlanning.size(width: Double(sourceSize.width), height: Double(sourceSize.height), maxSide: choice.gif.maxSide)
            bytes = ExportPlanning.gifBytes(duration: duration, width: size.width, height: size.height, settings: choice.gif)
        }
        var text = "about " + Format.bytes(bytes)
        if choice.format == .video { text += " · " + (Double(bitrate) / 1_000_000).formatted(.number.precision(.fractionLength(1))) + " Mb/s" }
        if choice.format == .gif { text += " · \(ExportPlanning.GIFFramePlan(duration: duration, settings: choice.gif)?.count ?? 0) frames" }
        return text
    }
    private var footer: String {
        switch choice.format {
        case .video: return "HEVC keeps the same look in about half the space of H.264. Smaller qualities and resolutions save the most; Maximum keeps nearly every detail."
        case .gif: return "GIFs grow fast with size and frame rate. Compression uses fewer shades and merges repeated frames. At most \(ExportPlanning.gifFrameLimit) frames."
        case .audio: return "AAC audio in an M4A file."
        }
    }
}
