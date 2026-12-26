import SwiftUI
import AVFoundation
import FileManagerCore

/// Where the cover, the title and the lyrics of a song stand in a window of this size.
struct AudioLayout: Equatable {
    let cover: CGRect
    let words: CGRect
    let lyrics: CGRect?

    init(_ size: CGSize, insets: EdgeInsets, lyrics wanted: Bool) {
        // The bars above and below stay free.
        let area = CGRect(x: insets.leading + 20, y: insets.top + 60, width: max(1, size.width - insets.leading - insets.trailing - 40),
                          height: max(1, size.height - insets.top - insets.bottom - 60 - 140))
        let words: CGFloat = 96
        if wanted, area.width > area.height * 1.15 {
            let half = area.width * 0.44, side = max(40, min(half, area.height - words, 520))
            cover = CGRect(x: area.minX + (half - side) / 2, y: area.midY - (side + words) / 2, width: side, height: side)
            self.words = CGRect(x: area.minX, y: cover.maxY, width: half, height: words)
            lyrics = CGRect(x: area.minX + area.width * 0.5, y: area.minY, width: area.width * 0.5, height: area.height)
        } else if wanted {
            let side = max(40, min(area.width * 0.5, area.height * 0.24))
            cover = CGRect(x: area.midX - side / 2, y: area.minY, width: side, height: side)
            self.words = CGRect(x: area.minX, y: cover.maxY, width: area.width, height: 56)
            lyrics = CGRect(x: area.minX, y: self.words.maxY, width: area.width, height: max(1, area.maxY - self.words.maxY))
        } else {
            let side = max(40, min(area.width * 0.8, area.height - words, 560))
            cover = CGRect(x: area.midX - side / 2, y: area.midY - (side + words) / 2, width: side, height: side)
            self.words = CGRect(x: area.minX, y: cover.maxY, width: area.width, height: words)
            lyrics = nil
        }
    }
}

/// Music: the cover from the file's tags on a field of its own colors, and full screen its name and the
/// waveform with the played part highlighted.
struct AudioArtwork: View {
    @ObservedObject var playback: PlaybackController
    /// The bars' room, full screen; nil in a pane, which shows the cover alone.
    var insets: EdgeInsets?
    @State private var peaks: [Float] = []
    @State private var cover: UIImage?
    @State private var field: [Color] = []

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                background
                if let insets {
                    let layout = AudioLayout(size, insets: insets, lyrics: playback.hasLyrics)
                    artwork(layout.cover.width, playing: playback.playing).position(x: layout.cover.midX, y: layout.cover.midY)
                    words(layout).frame(width: layout.words.width, height: layout.words.height).position(x: layout.words.midX, y: layout.words.midY)
                } else {
                    let side = max(24, min(size.width * 0.5, size.height * 0.62))
                    artwork(side, playing: playback.playing).position(x: size.width / 2, y: size.height / 2)
                }
            }
            .motion(Design.Motion.move, value: playback.hasLyrics)
        }
        .motion(Design.Motion.fade, value: cover == nil)
        .task(id: playback.duration > 0) { await readCover() }
        .task(id: insets != nil && playback.duration > 0) { await readPeaks() }
    }

    /// Still, and drawn from nine colors of the cover: a large live blur would cost power for as long as it plays.
    private var background: some View {
        let tint = Design.color(.audio)
        return ZStack {
            Color.black
            if field.count == 9 {
                MeshGradient(width: 3, height: 3, points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5, 0.5], [1, 0.5], [0, 1], [0.5, 1], [1, 1]], colors: field).opacity(0.7)
            } else { LinearGradient(colors: [tint.opacity(0.5), .black], startPoint: .top, endPoint: .bottom) }
        }
    }

    private func artwork(_ side: CGFloat, playing: Bool) -> some View {
        ZStack {
            if let cover { Image(uiImage: cover).resizable().scaledToFill() }
            else {
                RecordDisc(turning: playing)
            }
        }
        .frame(width: side, height: side)
        .clipShape(.rounded(cover == nil ? side / 2 : min(Design.Radius.panel, side * 0.08)))
        .elevation(.lifted)
        // At rest the cover steps back a little.
        .scaleEffect(insets == nil || playing ? 1 : 0.9)
        .motion(Design.Motion.lift, value: playing)
        .accessibilityHidden(true)
    }

    private func words(_ layout: AudioLayout) -> some View {
        VStack(spacing: Design.Space.m) {
            Text((playback.file.entry.displayedName as NSString).deletingPathExtension).font(Design.Typography.title).foregroundStyle(.white).lineLimit(1)
            if layout.words.height > 80, !peaks.isEmpty {
                WaveformView(peaks: peaks, clock: playback.clock, duration: playback.duration).frame(maxWidth: 560).frame(height: 36).transition(.opacity)
            }
        }
        .padding(.horizontal, Design.Space.l)
    }

    private func readCover() async {
        guard cover == nil, playback.duration > 0, let asset = playback.asset, !playback.streamed, let items = try? await asset.load(.commonMetadata),
              let artwork = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first,
              let data = try? await artwork.load(.dataValue) else { return }
        guard let image = await ThumbnailWorker.shared.image(data: data, dimension: 1200), !Task.isCancelled else { return }
        cover = image; field = Self.colors(of: image)
    }
    private func readPeaks() async {
        guard insets != nil, playback.duration > 0, peaks.isEmpty, let asset = playback.asset, !playback.streamed else { return }
        let entry = playback.file.entry
        let result = await Waveform.shared.peaks(for: entry.id + ":" + entry.modified.timeIntervalSince1970.description, asset: asset)
        if !Task.isCancelled { peaks = result }
    }

    /// Nine colors, three by three, of a picture, kept dark enough for white text.
    static func colors(of image: UIImage) -> [Color] {
        guard let source = image.cgImage,
              let context = CGContext(data: nil, width: 3, height: 3, bitsPerComponent: 8, bytesPerRow: 12, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: 3, height: 3))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        return (0..<9).map { index in
            let red = Double(pixels[index * 4]) / 255, green = Double(pixels[index * 4 + 1]) / 255, blue = Double(pixels[index * 4 + 2]) / 255
            let light = 0.299 * red + 0.587 * green + 0.114 * blue, scale = light > 0.45 ? 0.45 / light : 1
            return Color(.sRGB, red: red * scale, green: green * scale, blue: blue * scale)
        }
    }
}

/// A song without a cover: a record that turns while it plays.
private struct RecordDisc: View {
    let turning: Bool
    var body: some View {
        let tint = Design.color(.audio)
        GeometryReader { bounds in
            let side = min(bounds.size.width, bounds.size.height)
            Ambient(active: turning) { time in
                ZStack {
                    Circle().fill(Color(white: 0.09))
                    ForEach(0..<7, id: \.self) { ring in
                        Circle().strokeBorder(.white.opacity(0.07), lineWidth: 1).padding(side * (0.04 + 0.04 * CGFloat(ring)))
                    }
                    // Light on the grooves stands still; the label turns.
                    Circle().fill(AngularGradient(colors: [.white.opacity(0.16), .clear, .clear, .white.opacity(0.12), .clear, .clear, .white.opacity(0.16)], center: .center))
                    ZStack {
                        Circle().fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.3), tint], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "music.note").font(.system(size: side * 0.12, weight: .semibold)).foregroundStyle(.white).offset(y: -side * 0.07)
                        Circle().fill(Color(white: 0.09)).frame(width: side * 0.04, height: side * 0.04)
                    }
                    .frame(width: side * 0.4, height: side * 0.4)
                    .rotationEffect(.degrees(time * 60))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

extension PlaybackController {
    /// A song whose lyrics (an `.lrc` beside it, or timed text in the file) are on.
    var hasLyrics: Bool { file.entry.kind == .audio && externalSubtitles?.cues.isEmpty == false && subtitleChoice.hasPrefix("external:") }
}

/// The words of a song, the line being sung in front. A tap on a line goes there; scrolled by hand, they
/// follow the song again after a moment.
struct LyricsView: View {
    @ObservedObject var playback: PlaybackController
    @State private var lines: [SubtitleCue] = []
    @State private var starts: [Double] = []
    @State private var current: Int?
    @State private var handsOff = Date.distantPast

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Design.Space.xs) {
                    ForEach(lines.indices, id: \.self) { index in line(index) }
                }
                .padding(.vertical, 120)
            }
            .scrollIndicators(.hidden)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14), .init(color: .black, location: 0.86), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .onScrollPhaseChange { _, phase in if phase == .interacting { handsOff = Date().addingTimeInterval(4) } }
            .onChange(of: playback.externalSubtitles, initial: true) { _, track in
                lines = track?.cues ?? []; starts = lines.map(\.start); current = nil
                follow(proxy, animated: false)
            }
            // Redrawn when the line changes, not with every tick of the clock.
            .onReceive(playback.clock.$seconds) { _ in follow(proxy, animated: true) }
        }
        .accessibilityIdentifier("player.lyrics")
    }
    private func line(_ index: Int) -> some View {
        let now = index == current
        return Button { Haptics.select(); handsOff = .distantPast; playback.go(to: lines[index].start + playback.subtitleDelay) } label: {
            Text(lines[index].text).font(Design.Typography.title).multilineTextAlignment(.leading)
                .foregroundStyle(.white.opacity(now ? 1 : 0.38))
                .scaleEffect(now ? 1 : 0.96, anchor: .leading)
                .frame(maxWidth: .infinity, minHeight: Design.Size.touch, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard).accessibilityAddTraits(now ? .isSelected : [])
        .id(index)
    }
    private func follow(_ proxy: ScrollViewProxy, animated: Bool) {
        let index = LyricsLine.index(at: playback.clock.seconds - playback.subtitleDelay, starts: starts)
        guard index != current else { return }
        func move() { current = index; if Date() >= handsOff, let index { proxy.scrollTo(index, anchor: .center) } }
        if animated { Design.Motion.run(Design.Motion.move, move) } else { move() }
    }
}
