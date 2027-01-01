import SwiftUI
import FileManagerCore

/// Appearance shared by every tile, computed once per update instead of each tile observing
/// the whole app model (B-22).
struct TileStyle: Equatable {
    var tileSize = TileSize.usual
    /// Names on gallery tiles (photos, GIFs, videos) are hidden.
    var hideNames = false
    /// Gallery look: picture fills the cell, name over it.
    var gallery = false
    var showExtensions = true
    var showsLocations = false
    var rootName = "My Files"
    var obscured = false
    var session = UUID()
    var selecting = false
    /// The picture's side in points (pictures are square), set per cell by the list.
    var pictureSide: CGFloat = 0
    /// A presentation can freeze a live thumbnail without changing its
    /// stored choice or forcing a different on-disk cache variant.
    var allowLiveThumbnails = true
    /// A minimized saved group must never open the original just to draw its dock.
    var savedDockIconOnly = false
    /// Separate from whether this folder wants live thumbnails: covering a
    /// presentation pauses them without changing cache variants.
    var presentationVisible = true
    /// Height of the (square) image area of a standard grid tile.
    var imageHeight: CGFloat { (tileSize - 12).rounded() }
    /// The rendered size, in pixels, of this cell's picture.
    var bucket: Int { ThumbnailPlan.bucket(pixels: Double(pictureSide > 0 ? pictureSide : imageHeight) * TileStyle.scale) }
    /// Every iPad screen this app runs on draws two pixels per point.
    static let scale = 2.0
    func displayName(_ entry: ExplorerEntry) -> String {
        if let title = entry.albumTitle { return title }
        guard !showExtensions, !entry.folder else { return entry.name }
        let ext = ExplorerArrangement.pathExtension(entry.name)
        guard !ext.isEmpty, entry.name.count > ext.count + 1 else { return entry.name }
        return String(entry.name.dropLast(ext.count + 1))
    }
}

/// The picture part of a tile: a square still from `ThumbnailLoader`, or for a video with a live
/// thumbnail its few small frames, flipped by `FlipbookClock`. A picture in memory shows in the
/// same frame the cell is configured; otherwise a tiny copy of it (when there is one) until the
/// real one is read from disk or made, so fast scrolling never shows empty tiles.
struct TileImage: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    var body: some View {
        if entry.folder, let artwork = entry.annotation?.folderArtwork {
            FolderArtworkTile(entry: entry, style: style, model: model, symbolSize: symbolSize, artwork: artwork)
        } else {
            MediaTileImage(entry: entry, style: style, model: model, symbolSize: symbolSize)
        }
    }
}

struct MediaTileImage: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    var symbolSize: CGFloat = 38
    @Environment(\.thumbnailPlaybackVisible) private var parentVisible
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var clock = FlipbookClock.shared
    @ObservedObject private var pressure = ThumbnailPressure.shared
    @State private var image: UIImage?
    @State private var frames: FrameSet?
    /// What `image` or `frames` really show (variant and size); nil for the placeholder. A new
    /// choice for the same file keeps the old picture on screen until the new one is ready.
    @State private var shown: String?
    @State private var representedSource: String
    private var source: String { ThumbnailLoader.sourceIdentity(entry, session: style.session) }
    private var wantsLive: Bool { clock.allowsExtraction && !pressure.constrained && style.allowLiveThumbnails && ThumbnailLoader.live(entry) }
    private var presentationVisible: Bool { scenePhase == .active && parentVisible && style.presentationVisible }
    init(entry: ExplorerEntry, style: TileStyle, model: AppModel, symbolSize: CGFloat = 38) {
        self.entry = entry; self.style = style; self.model = model; self.symbolSize = symbolSize
        let allowLive = style.allowLiveThumbnails && FlipbookClock.shared.allowsExtraction && !ThumbnailPressure.shared.constrained
        let seed: ThumbnailSeed = style.obscured ? .empty : ThumbnailLoader.shared.seed(entry, bucket: style.bucket, session: style.session, allowLive: allowLive)
        _representedSource = State(initialValue: ThumbnailLoader.sourceIdentity(entry, session: style.session))
        _shown = State(initialValue: seed.complete ? Self.shownKey(entry, style, live: allowLive && ThumbnailLoader.live(entry)) : nil)
        _frames = State(initialValue: seed.frames)
        _image = State(initialValue: seed.image)
    }
    var body: some View {
        // The rectangle takes exactly the space offered; pictures fill it as an overlay, so a
        // picture of another shape never grows the tile past its cell.
        Rectangle().fill(Design.color(entry.kind).opacity(0.08).gradient)
            .overlay { picture }
            .clipped()
            .task(id: TaskKey(item: ThumbnailLoader.item(entry), variant: ThumbnailLoader.variant(entry), bucket: style.bucket, session: style.session, obscured: style.obscured, live: wantsLive, visible: presentationVisible, pressure: pressure.constrained)) { await stay() }
    }
    @ViewBuilder private var picture: some View {
        if !style.obscured, source == representedSource, let frames {
            if wantsLive { FlipbookView(frames: frames, motion: entry.thumbnail?.motion ?? LiveMotion()).environment(\.thumbnailPlaybackVisible, presentationVisible) }
            else if let first = frames.frames.first { Image(decorative: first, scale: 1).resizable().scaledToFill() }
        } else if !style.obscured, source == representedSource, let image {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            VStack(spacing: 8) {
                Image(systemName: entry.kind.symbol).font(.system(size: entry.folder ? symbolSize * 1.15 : symbolSize, weight: .light))
                    .symbolRenderingMode(.hierarchical).foregroundStyle(Design.color(entry.kind).gradient)
                if !entry.folder, !entry.ext.isEmpty, symbolSize > 24 {
                    Text(entry.ext.uppercased()).font(.system(size: 9, weight: .bold, design: .rounded)).tracking(1.5)
                        .foregroundStyle(Design.color(entry.kind).opacity(0.7)).lineLimit(1)
                }
            }
            .padding(6)
        }
    }
    private struct TaskKey: Equatable { let item: String; let variant: String; let bucket: Int; let session: UUID; let obscured: Bool; let live: Bool; let visible: Bool; let pressure: Bool }
    private static func shownKey(_ entry: ExplorerEntry, _ style: TileStyle, live: Bool) -> String {
        ThumbnailLoader.item(entry) + "|" + ThumbnailLoader.variant(entry) + "|\(style.bucket)|" + style.session.uuidString + "|\(live)"
    }
    private static func side(_ image: UIImage) -> CGFloat { image.size.width * image.scale }
    /// The pixels of what is on the tile now.
    private var held: CGFloat { frames?.frames.first.map { CGFloat($0.width) } ?? image.map(Self.side) ?? 0 }
    /// Still in view, a tile whose picture failed asks again once the wait for it is over, a few times at most.
    private func stay() async {
        await load()
        for _ in FailureMemory<String>.patience {
            guard shown == nil, !Task.isCancelled, !style.obscured, presentationVisible, !style.savedDockIconOnly, style.session == model.presentationID,
                  let pause = ThumbnailLoader.shared.pause(entry, bucket: style.bucket, session: style.session) else { return }
            do { try await Task.sleep(for: .seconds(pause)) } catch { return }
            await load()
        }
    }
    private func load() async {
        guard !style.obscured, ThumbnailLoader.supports(entry) else { image = nil; frames = nil; shown = nil; return }
        if pressure.constrained, representedSource == source {
            // Do not rehydrate the caches that iPadOS asked to free: what the tile has stays, a loop as its first
            // picture. A tile without one still gets its still below, or rows scrolled to now would stay empty.
            if let first = frames?.frames.first { image = UIImage(cgImage: first); frames = nil; shown = nil; return }
            if image != nil, shown != nil { return }
        }
        // A full-screen movie/browser should not only pause the clock, it
        // should release this tile's interest in expensive frame extraction.
        guard presentationVisible, !Task.isCancelled else { return }
        let wanted = Self.shownKey(entry, style, live: wantsLive), requestedSource = source
        let loader = ThumbnailLoader.shared
        if representedSource != requestedSource {
            representedSource = requestedSource
            shown = nil; frames = nil
            image = loader.placeholder(entry, session: style.session)
        }
        guard shown != wanted else { return }
        let seed = loader.seed(entry, bucket: style.bucket, session: style.session, allowLive: wantsLive)
        if seed.complete {
            frames = seed.frames; image = seed.image; shown = wanted; return
        }
        // Another size of the same picture: what shows stays until there is a better one. A small copy in its place
        // would be stretched, and the tile look blurred for a moment.
        if let preview = seed.image, Self.side(preview) > held { image = preview; frames = nil }
        // A cold movie used to stay blank until every requested frame was decoded.
        // Show its chosen poster first and let the live upgrade happen independently.
        // A warm poster returns immediately from RAM without touching the source or disk.
        let poster: UIImage?
        if style.savedDockIconOnly { poster = await loader.savedDockPoster(for: entry, model: model) }
        else { poster = await loader.image(for: entry, bucket: style.bucket, model: model) }
        if let made = poster {
            guard !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID else { return }
            if !wantsLive || frames == nil { image = made; frames = nil }
            if !wantsLive { shown = wanted; return }
        }
        guard wantsLive, !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID,
              let set = await loader.frames(for: entry, bucket: style.bucket, model: model),
              !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID else { return }
        frames = set; image = nil; shown = wanted
    }
}

/// A visible tile and its length label share one poster request. Duration is metadata
/// inside the existing picture packet, not a new file or a second read of the movie.
struct LengthLabel: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    @Environment(\.thumbnailPlaybackVisible) private var parentVisible
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pressure = ThumbnailPressure.shared
    @State private var seconds: Double?
    private var visible: Bool { parentVisible && style.presentationVisible && !style.obscured && scenePhase == .active && !pressure.constrained }
    private struct Key: Equatable { let source: String; let bucket: Int; let visible: Bool }
    var body: some View {
        Group { if let seconds { Text(PlayerTime.text(seconds)).monospacedDigit() } }
            .task(id: Key(source: ThumbnailLoader.key(entry, session: style.session), bucket: style.bucket, visible: visible)) {
                let session = style.session
                seconds = entry.duration ?? DurationStore.shared.cached(entry, session: session)
                guard seconds == nil, visible, session == model.presentationID else { return }
                _ = await ThumbnailLoader.shared.image(for: entry, bucket: style.bucket, model: model)
                guard !Task.isCancelled, session == model.presentationID else { return }
                if let cached = DurationStore.shared.cached(entry, session: session) { seconds = cached; return }
                // Old packets and movies that cannot supply a poster still get a length.
                let duration = await DurationStore.shared.duration(for: entry, model: model)
                if !Task.isCancelled, session == model.presentationID { seconds = duration }
            }
    }
}
