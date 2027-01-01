import SwiftUI
import FileManagerCore

/// The picture itself: video, a song's cover, photo or GIF, with zoom and pan, and subtitles.
struct MediaCanvas: View {
    @ObservedObject var item: MediaItem
    let stage: MediaStage
    /// Full screen, the bars' room; nil in a pane.
    var insets: EdgeInsets?
    @State private var kenBurns = false

    var body: some View {
        GeometryReader { geometry in
            let size = item.playback?.videoSize ?? item.imageSize
            let viewport = MediaGeometry.viewport(item.viewport, sourceWidth: size.width, sourceHeight: size.height, width: geometry.size.width, height: geometry.size.height)
            ZStack {
                media
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // The stretch is the resistance fingers feel past the zoom and pan limits.
                    .scaleEffect(viewport.zoom * (kenBurns ? 1.12 : 1) * item.stretch.zoom)
                    .offset(x: viewport.x * geometry.size.width + item.stretch.x, y: viewport.y * geometry.size.height + item.stretch.y)
                    .clipped()
                if let playback = item.playback { SubtitleOverlay(playback: playback, size: geometry.size, lyricsShown: insets != nil) }
            }
        }
        .onAppear(perform: startKenBurns)
        .onChange(of: item.imagePaused) { _, _ in startKenBurns() }
    }

    @ViewBuilder private var media: some View {
        if let playback = item.playback {
            if item.kind == .audio { AudioArtwork(playback: playback, insets: insets) } else { VideoCanvas(playback: playback, item: item, pane: insets == nil) }
        }
        else if let image = item.image { Image(uiImage: image).resizable().aspectRatio(contentMode: item.fill ? .fill : .fit) }
        else if let source = item.gifSource { AnimatedImage(source: source, poster: item.poster, paused: item.imagePaused) }
        // This entire layer is noninteractive and follows the photo's zoom/pan.
        // The error and its recovery action live in the chrome above the gesture surface.
        else if item.error == nil { LoadingState() }
    }

    /// Ken Burns: a slow push-in while a slideshow photo is shown.
    private func startKenBurns() {
        guard item.kind == .image, stage.slideTransition(for: item) == .kenBurns, !item.imagePaused, !UIAccessibility.isReduceMotionEnabled else { kenBurns = false; return }
        let duration = stage.playlist(of: item)?.slides ?? 6
        kenBurns = false
        withAnimation(.linear(duration: duration)) { kenBurns = true }
    }
}

private struct VideoCanvas: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playback: PlaybackController
    @ObservedObject var item: MediaItem
    /// In a picture, not the whole screen.
    let pane: Bool
    var body: some View {
        let waiting = !playback.pictured && playback.error == nil
        ZStack {
            PlaybackSurface(playback: playback, fill: item.fill)
            if waiting { opening.transition(.opacity) }
        }
        .motion(Design.Motion.fade, value: waiting)
    }
    /// The file's thumbnail, which is in memory: never a black card.
    private var opening: some View {
        TileImage(entry: item.file.entry, style: TileStyle(obscured: model.obscured, session: model.presentationID, pictureSide: 180, allowLiveThumbnails: false), model: model)
            .aspectRatio(pane ? nil : item.aspect.map { CGFloat($0) } ?? 1, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Subtitles drawn by the app (one style for both decoders), sized to the window. In a pane a song's
/// lyrics show here too, a line at a time.
struct SubtitleOverlay: View {
    @ObservedObject var playback: PlaybackController
    let size: CGSize
    /// The player shows all the lyrics itself.
    var lyricsShown = false
    @AppStorage("subtitleSize") private var subtitleSize = 1.0
    @AppStorage("subtitleBackground") private var subtitleBackground = true
    @AppStorage("subtitleYellow") private var subtitleYellow = false
    @AppStorage("subtitleLift") private var subtitleLift = 0.06
    var body: some View {
        if let text = playback.subtitleText, !text.isEmpty, !(lyricsShown && playback.hasLyrics) {
            // Sized by the picture, as on a film, not by the text size of the interface.
            let base = min(size.width, size.height * 1.6) * 0.032
            Text(text)
                .font(.system(size: max(11, base * CGFloat(subtitleSize)), weight: .semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(subtitleYellow ? Color.yellow : Color.white)
                .shadow(color: .black.opacity(subtitleBackground ? 0 : 0.9), radius: 2, x: 0, y: 1)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(subtitleBackground ? Color.black.opacity(0.62) : Color.clear, in: .rounded(Design.Radius.small))
                .frame(maxWidth: size.width * 0.9)
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .padding(.bottom, size.height * CGFloat(subtitleLift) + 8)
                .allowsHitTesting(false)
                .accessibilityIdentifier("player.subtitle")
        }
    }
}
