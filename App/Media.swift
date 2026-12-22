import SwiftUI
import AVKit
import PDFKit
import QuickLook
import WebKit
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore

actor ThumbnailWorker {
    static let shared = ThumbnailWorker()
    func image(file: OpenFile, dimension: Int = 640) -> UIImage? {
        guard let source = file.imageSource(), CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: dimension, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    func image(data: Data, dimension: Int = 640, frame: Int = 0) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: dimension, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, frame % CGImageSourceGetCount(source), options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    func image(url: URL, dimension: Int = 640) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: dimension, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }; return UIImage(cgImage: cg)
    }
}

/// Appearance shared by every tile, computed once per update instead of each tile observing
/// the whole app model (B-22).
struct TileStyle: Equatable {
    var tileSize = 180.0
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
    var hidesStandardNames = false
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
            .task(id: TaskKey(item: ThumbnailLoader.item(entry), variant: ThumbnailLoader.variant(entry), bucket: style.bucket, session: style.session, obscured: style.obscured, live: wantsLive, visible: presentationVisible, pressure: pressure.constrained)) { await load() }
    }
    @ViewBuilder private var picture: some View {
        if !style.obscured, source == representedSource, let frames {
            if wantsLive { FlipbookView(frames: frames).environment(\.thumbnailPlaybackVisible, presentationVisible) }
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
    private func load() async {
        guard !style.obscured, ThumbnailLoader.supports(entry) else { image = nil; frames = nil; shown = nil; return }
        if pressure.constrained {
            if representedSource != source { image = nil; representedSource = source }
            else if let first = frames?.frames.first { image = UIImage(cgImage: first) }
            frames = nil; shown = nil
            // Do not immediately rehydrate the caches that iPadOS asked to free.
            return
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
        if let preview = seed.image { image = preview; frames = nil }
        // A cold movie used to stay blank until every requested frame was decoded.
        // Show its chosen poster first and let the live upgrade happen independently.
        // A warm poster returns immediately from RAM without touching the source or disk.
        let poster: UIImage?
        if style.savedDockIconOnly { poster = await loader.savedDockPoster(for: entry, model: model) }
        else { poster = await loader.image(for: entry, bucket: style.bucket, model: model) }
        if let made = poster {
            guard !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID else { return }
            image = made; frames = nil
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

/// A grid tile. Two looks:
/// - Gallery (photos, GIFs and videos in their own sections): the picture fills the whole cell,
///   cells almost touch, and the name is small text on the picture (or hidden entirely).
/// - Standard (folders and documents): picture, then the name and details under it.
struct FileTile: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    var artwork: ExplorerEntry? = nil
    var subtitleOverride: String? = nil
    var body: some View {
        Group {
            if style.gallery { gallery } else { standard }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.displayedName)
        .accessibilityValue(subtitleOverride ?? entry.accessibilityDetail)
    }
    private var gallery: some View {
        ExplorerArtworkImage(entry: entry, artwork: artwork, style: style, model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if !style.hideNames {
                    // Small, one line, ending in "…" when long; no band over the picture, only a
                    // soft shadow for contrast. Right-to-left names sit in the lower right.
                    let name = style.displayName(entry)
                    let rightToLeft = Self.readsRightToLeft(name)
                    Text(name).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(1).truncationMode(.tail)
                        .shadow(color: .black.opacity(0.85), radius: 1.5, y: 0.5)
                        .shadow(color: .black.opacity(0.4), radius: 4)
                        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                        .frame(maxWidth: .infinity, alignment: rightToLeft ? .trailing : .leading)
                        .padding(.horizontal, 5).padding(.bottom, 3)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if entry.kind == .video { Image(systemName: "play.fill"); LengthLabel(entry: entry, style: style, model: model) }
                }
                .font(.system(size: 10, weight: .bold)).foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 2)
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small - 2, style: .continuous))
    }
    private var standard: some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            ExplorerArtworkImage(entry: entry, artwork: artwork, style: style, model: model)
                .frame(height: style.imageHeight)
                .overlay(alignment: .bottomTrailing) { badge }
                .clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous))
                .padding(.bottom, Design.Space.xs)
            if !style.hidesStandardNames {
                Text(style.displayName(entry)).font(.subheadline.weight(.medium)).lineLimit(2).foregroundStyle(.primary)
                Text(subtitleOverride ?? entry.secondaryLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if style.showsLocations {
                Label(entry.location.map { $0.isEmpty ? style.rootName : $0 } ?? " ", systemImage: "folder").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
    }
    /// True when the first letter with a direction is Hebrew, Arabic, Syriac, Thaana or N'Ko.
    static func readsRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
            default:
                if CharacterSet.letters.contains(scalar) { return false }
            }
        }
        return false
    }
    @ViewBuilder private var badge: some View {
        if entry.kind == .video { Image(systemName: "play.fill").font(.caption).padding(9).background(.ultraThinMaterial, in: Circle()).padding(6) }
        else if entry.kind == .audio { Image(systemName: "waveform").font(.caption).padding(9).background(.ultraThinMaterial, in: Circle()).padding(6) }
    }
}

final class EncryptedAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let reader: CryptoReader
    let asset: AVURLAsset
    private let type: String
    private let queue = DispatchQueue(label: "FileManager.encrypted-media", qos: .userInitiated)
    init?(reader: CryptoReader, name: String, sourceID: UUID) {
        self.reader = reader
        // AVFoundation associates native reads and metadata with the URL. Give each
        // open file an opaque identity stable across its consumers, never a vault name.
        let ext = (name as NSString).pathExtension.lowercased()
        let mediaType = Self.validSuffix(ext) ? UTType(filenameExtension: ext) : nil
        type = mediaType?.identifier ?? UTType.data.identifier
        var components = URLComponents()
        components.scheme = "fm-encrypted"; components.host = "local"
        components.path = "/" + sourceID.uuidString
        if let mediaType, mediaType.isDeclared, let canonical = mediaType.preferredFilenameExtension,
           Self.validSuffix(canonical) { components.path += "." + canonical }
        guard let url = components.url else { return nil }
        asset = AVURLAsset(url: url)
        super.init(); asset.resourceLoader.setDelegate(self, queue: queue)
    }
    private static func validSuffix(_ ext: String) -> Bool {
        (1...16).contains(ext.utf8.count) && ext.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    }
    /// The actual requested range, not a synthetic EOF after a burst of
    /// read-ahead. AVFoundation decides when it has enough and cancels.
    struct Range: Equatable {
        private(set) var offset: UInt64
        let end: UInt64
        init?(size: UInt64, requested: Int64, current: Int64, length: Int, toEnd: Bool) {
            guard requested >= 0, toEnd || length >= 0 else { return nil }
            offset = UInt64(max(requested, current))
            let start = UInt64(requested), available = size - min(size, start)
            end = toEnd ? size : min(size, start) + min(available, UInt64(length))
            guard offset <= end else { return nil }
        }
        var complete: Bool { offset == end }
        var nextCount: Int {
            let chunk = UInt64(CryptoReader.chunkSize)
            return Int(min(end - offset, chunk - offset % chunk))
        }
        mutating func accept(_ count: Int) throws {
            guard count > 0, count <= nextCount else { throw FMError.invalidData }
            offset += UInt64(count)
        }
    }

    private final class Job {
        let request: AVAssetResourceLoadingRequest
        var range: Range
        let readAhead: Bool
        var served: UInt64 = 0
        var lastTurn: UInt64
        init(_ request: AVAssetResourceLoadingRequest, _ range: Range, readAhead: Bool, turn: UInt64) {
            self.request = request; self.range = range; self.readAhead = readAhead; lastTurn = turn
        }
    }
    private var jobs: [Job] = []
    private var turn: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private static let burst: UInt64 = 6 * 1_048_576

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let size = Int64(exactly: reader.size) else { request.finishLoading(with: FMError.tooLarge); return true }
        if let info = request.contentInformationRequest { info.contentType = type; info.contentLength = size; info.isByteRangeAccessSupported = true }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        guard let range = Range(size: reader.size, requested: data.requestedOffset, current: data.currentOffset,
                                length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource) else {
            request.finishLoading(with: FMError.invalidData); return true
        }
        guard !range.complete else { request.finishLoading(); return true }
        jobs.append(Job(request, range, readAhead: data.requestsAllDataToEndOfResource, turn: turn))
        schedule(after: 0) // A new seek preempts even a pending read-ahead delay.
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeAll { $0.request === request }; schedule(after: 0)
    }

    private func schedule(after milliseconds: Int) {
        guard !jobs.isEmpty else { timer?.schedule(deadline: .distantFuture); return }
        if timer == nil {
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.setEventHandler { [weak self] in self?.serve() }
            source.activate(); timer = source
        }
        timer?.schedule(deadline: .now() + .milliseconds(milliseconds))
    }
    deinit { timer?.cancel() }

    /// New seek requests get an immediate record; every fourth turn goes
    /// to the oldest unserved range so read-ahead cannot be starved forever.
    private func serve() {
        guard var job = jobs.last else { return }
        turn &+= 1
        if turn % 4 == 0 {
            for candidate in jobs where candidate.lastTurn < job.lastTurn { job = candidate }
        } else {
            for candidate in jobs.reversed() where candidate.served < job.served { job = candidate }
        }
        job.lastTurn = turn
        defer {
            // No unbounded intermediate buffer. Pace only speculative reads,
            // not finite demands, and give cancellations a turn between records.
            let urgent = jobs.contains { !$0.readAhead || $0.served < Self.burst }
            schedule(after: urgent ? 0 : 6)
        }
        func finish(_ error: Error?) {
            jobs.removeAll { $0 === job }
            guard !job.request.isCancelled else { return }
            if let error { job.request.finishLoading(with: error) } else { job.request.finishLoading() }
        }
        guard !job.request.isCancelled, let data = job.request.dataRequest else { finish(nil); return }
        do {
            let bytes = try reader.read(offset: job.range.offset, count: job.range.nextCount)
            try job.range.accept(bytes.count)
            guard !job.request.isCancelled else { finish(nil); return }
            data.respond(with: bytes); job.served += UInt64(bytes.count)
            if job.range.complete { finish(nil) }
        } catch { finish(error) }
    }
}

struct FilePreview: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    @State private var bytes: Data?
    @State private var pdf: PDFPresentation?
    @State private var text = ""
    @State private var original = ""
    @State private var baseline: Data?
    @State private var baselineIdentity: PublicFileIdentity?
    @State private var baselineSession: UUID?
    @State private var saving = false
    @State private var error: String?
    @State private var loaded = false
    @State private var temp: ProtectedPreviewFile?
    @State private var allowTemp = false
    @State private var leaving = false
    @State private var materializeTask: Task<Void, Never>?
    @State private var materializing = false
    var body: some View {
        NavigationStack {
            Group {
                if file.entry.kind == .pdf, let pdf {
                    switch pdf {
                    case .paged(let document): PrivatePDFReader(document: document)
                    case .native(let opened): PDFViewRepresentable(document: opened.document)
                    }
                }
                else if file.entry.kind == .text, loaded { TextEditor(text: $text).font(.system(.body, design: .monospaced)).padding(8).accessibilityIdentifier("editor.text").disabled(file.entry.inTrash) }
                else if file.entry.kind == .html, let bytes { OfflineHTML(data: bytes) }
                else if file.entry.kind == .archive { ArchiveView(file: file) }
                else if file.entry.kind == .document, let url = temp?.url ?? file.url { QuickLookView(url: url) }
                else if let error { ContentUnavailableView("Preview unavailable", systemImage: file.entry.kind.symbol, description: Text(error)) }
                else { ProgressView("Opening…") }
            }
            .appNavigationTitle(file.entry.displayedName).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let note = file.entry.annotation?.note {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text(file.entry.displayedName).font(.headline).lineLimit(1)
                            FileDescriptionLine(text: note)
                        }.frame(maxWidth: 320)
                    }
                }
                ToolbarItem(placement: .cancellationAction) { Button("Done") { if text != original { leaving = true } else { model.closePreview() } }.disabled(saving) }
                ToolbarItemGroup(placement: .primaryAction) {
                    if file.entry.kind == .text { Button("Save", action: save).disabled(file.entry.inTrash || !loaded || saving || baseline == nil || text == original) }
                    if file.reader != nil && file.entry.kind == .document && temp == nil { Button("System preview") { allowTemp = true }.disabled(materializing) }
                    if !file.entry.inTrash {
                        Menu("More", systemImage: "ellipsis.circle") { ShareOpenedFileButton(entry: file.entry) }
                            .accessibilityIdentifier("preview.more")
                    }
                }
            }
        }
        .task { await load() }
        .onChange(of: text) { _, value in
            if loaded, model.opened?.id == file.id {
                model.previewWorkspace.note = value == original ? nil : value
                model.previewWorkspace.noteBaseline = value == original ? nil : baseline
                model.previewWorkspace.noteIdentity = value == original ? nil : baselineIdentity
            }
        }
        .confirmationDialog("Discard unsaved changes?", isPresented: $leaving) { Button("Discard", role: .destructive) { model.closePreview() }; Button("Keep editing", role: .cancel) {} }
        .alert("Document", isPresented: Binding(get: { loaded && error != nil }, set: { if !$0 { error = nil } })) { Button("OK") { error = nil } } message: { Text(error ?? "") }
        .alert("Create a temporary decrypted copy?", isPresented: $allowTemp) {
            Button("Create protected copy") { materializeTask = Task { await materialize() } }; Button("Cancel", role: .cancel) {}
        } message: { Text("This viewer requires a file URL. A protected temporary copy will be removed when the viewer closes or the app locks.") }
        .onDisappear { model.previewDisappeared(file); materializeTask?.cancel(); temp = nil; pdf = nil; bytes = nil; text = ""; original = ""; baseline = nil; baselineIdentity = nil; baselineSession = nil }
    }
    @MainActor private func load() async {
        do {
            switch file.entry.kind {
            case .pdf:
                let scope = ExplorerPresentationScope.current(model)
                if file.reader != nil, model.privateAlbumSession == nil { throw FMError.locked }
                let document = try await PDFPresentation.open(file)
                guard !Task.isCancelled, scope == ExplorerPresentationScope.current(model), model.opened?.id == file.id else { return }
                pdf = document
            case .html:
                let content = try await BackgroundWork.run { [file] in try file.data(limit: DeviceBudget.documentBytes) }
                guard !Task.isCancelled, model.opened?.id == file.id else { return }
                bytes = content
            case .text:
                let session = model.privateAlbumSession, origin = model.fileInteractionSession
                if file.reader != nil, session == nil { throw FMError.locked }
                let loadedDocument = try await BackgroundWork.run { [file] in
                    let identity = file.url.flatMap(PublicFileIdentity.read)
                    if let expected = file.entry.publicIdentity, identity != expected { throw FMError.conflict }
                    let data = try file.data(limit: 8 * 1_048_576)
                    guard file.url.flatMap(PublicFileIdentity.read) == identity else { throw FMError.conflict }
                    guard let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                        throw FMError.unsupported("The text encoding is not UTF-8 or UTF-16. Export to open in another editor.")
                    }
                    return (decoded, Checksum.sha256(data), identity)
                }
                try Task.checkCancellation()
                guard origin == model.fileInteractionSession, model.opened?.id == file.id,
                      file.reader == nil || session == model.privateAlbumSession else { return }
                let decoded = loadedDocument.0
                baselineSession = session
                let workspace = model.previewWorkspace
                baseline = workspace.note != nil ? workspace.noteBaseline ?? loadedDocument.1 : loadedDocument.1
                baselineIdentity = workspace.note != nil ? workspace.noteIdentity ?? loadedDocument.2 : loadedDocument.2
                original = decoded; text = workspace.note ?? decoded; loaded = true
            case .document:
                if file.url == nil { error = "Office and other system document previews require a protected temporary copy. Tap System preview to create one." }
            default: break
            }
        } catch is CancellationError {} catch { if model.opened?.id == file.id { self.error = error.localizedDescription } }
    }
    @MainActor private func save() {
        guard !saving, !file.entry.inTrash, let expected = baseline else { return }
        let content = text, identity = baselineIdentity, origin = model.fileInteractionSession, session = baselineSession
        guard model.opened?.id == file.id, file.reader == nil || (session != nil && session == model.privateAlbumSession) else { return }
        saving = true
        model.startJob("Saving " + file.entry.name, symbol: "square.and.arrow.down", weight: .light,
                       onError: { failure in
            error = (failure as? FMError) == .conflict
                ? "The original changed while you were editing. Your draft is still here; copy it or reopen the original before replacing it."
                : failure.localizedDescription
        }, cleanup: { saving = false }) { _ in
            let digest = try await BackgroundWork.run { Checksum.sha256(Data(content.utf8)) }
            guard origin == model.fileInteractionSession else { throw CancellationError() }
            var rebound: (PublicFileIdentity, PublicFileIdentity)?, savedIdentity = identity
            if let id = file.entry.vaultID {
                guard let session else { throw FMError.locked }
                try await model.vault.saveText(id, text: content, expectedDigest: expected, session: session)
            } else if let path = file.entry.publicPath {
                let (old, new) = try await model.publicStore.writeText(content, path: path, expectedDigest: expected, expectedIdentity: identity)
                savedIdentity = new
                if let old, let new, old != new { rebound = (old, new) }
            }
            if origin == model.fileInteractionSession, model.opened?.id == file.id {
                original = content; baseline = digest; baselineIdentity = savedIdentity
                if let new = baselineIdentity { model.opened?.entry.publicIdentity = new }
                model.previewWorkspace.note = text == content ? nil : text
                model.previewWorkspace.noteBaseline = text == content ? nil : digest
                model.previewWorkspace.noteIdentity = text == content ? nil : baselineIdentity
            }
            // The bytes already committed; a metadata conflict must not report
            // that the document itself failed to save.
            if let path = file.entry.publicPath, let (old, new) = rebound {
                do { try await model.rebindPublicAlbumOriginal(path: path, from: old, to: new) }
                catch { if origin == model.fileInteractionSession { model.notice = "Saved the document, but an album item needs relinking." } }
            }
        }
    }
    @MainActor private func materialize() async {
        guard !materializing, temp == nil, model.inVault, model.opened?.id == file.id else { return }
        let session = model.presentationID
        materializing = true
        defer { materializing = false }
        do {
            let result = try await ProtectedPreviewFile.make(file)
            // If the sheet closed, the user opened another file, or the vault
            // re-locked during IO, releasing this lease immediately unlinks it.
            guard !Task.isCancelled, model.inVault, session == model.presentationID, model.opened?.id == file.id else { return }
            temp = result
        } catch is CancellationError {} catch { if model.opened?.id == file.id { self.error = error.localizedDescription } }
    }
}

struct PDFViewRepresentable: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView { let view = PDFView(); view.autoScales = true; view.displayMode = .singlePageContinuous; view.document = document; return view }
    func updateUIView(_ uiView: PDFView, context: Context) { if uiView.document !== document { uiView.document = document } }
}
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url) }
    func makeUIViewController(context: Context) -> QLPreviewController { let view = QLPreviewController(); view.dataSource = context.coordinator; return view }
    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL; init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
struct OfflineHTML: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent(); config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        // CSP blocks network/subresources even when HTML contains remote tracking images.
        let html = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:;\">" + (String(data: data, encoding: .utf8) ?? "")
        view.loadHTMLString(html, baseURL: nil); return view
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.request.url?.scheme == "about" ? .allow : .cancel)
        }
    }
}
struct AnimatedImage: UIViewRepresentable {
    let source: GIFFrameSource
    let poster: UIImage?
    let paused: Bool
    func makeUIView(context: Context) -> GIFSurface { GIFSurface() }
    func updateUIView(_ view: GIFSurface, context: Context) { view.set(source: source, poster: poster, paused: paused) }
    static func dismantleUIView(_ view: GIFSurface, coordinator: ()) { view.stop() }
}

/// Decode just the next frame, off-main, while the current frame is visible.
/// There is no polling or display link. Pausing retains the current picture and
/// remaining duration; hidden/shelved windows issue no next-frame requests.
final class GIFSurface: UIView {
    private let imageView = UIImageView()
    private var source: GIFFrameSource?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var observers: [NSObjectProtocol] = []
    private var paused = false
    private var active = UIApplication.shared.applicationState == .active
    private var underPressure = false
    private var shownIndex: Int?, frameCount = 0, shownSide = 0
    private var remaining = 0.0
    private var deadline: CFTimeInterval?
    private struct Key: Equatable { let side: Int; let paused: Bool }
    private var running: Key?

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFit; imageView.clipsToBounds = true; addSubview(imageView)
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.active = false; self?.reconcile() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.active = true; self?.underPressure = false; self?.reconcile() }
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.memoryWarning() }
            }
        ]
    }
    required init?(coder: NSCoder) { nil }
    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) }; task?.cancel() }
    override func layoutSubviews() { super.layoutSubviews(); imageView.frame = bounds; reconcile() }
    override func didMoveToWindow() { super.didMoveToWindow(); reconcile() }
    func set(source next: GIFFrameSource, poster: UIImage?, paused: Bool) {
        if source !== next {
            suspend(); source = next; imageView.image = poster
            shownIndex = nil; shownSide = 0; frameCount = 0; remaining = 0
        } else if imageView.image == nil { imageView.image = poster }
        self.paused = paused
        reconcile()
    }
    private func suspend() {
        if let deadline { remaining = max(0, deadline - CACurrentMediaTime()) }
        deadline = nil; generation = UUID(); task?.cancel(); task = nil; running = nil
    }
    private func memoryWarning() {
        suspend(); underPressure = true
        if let source { Task { await source.discardCachedInput() } }
        reconcile()
    }
    private func reconcile() {
        guard let source, active, window != nil, !bounds.isEmpty else { if running != nil { suspend() }; return }
        let pixels = max(bounds.width, bounds.height) * max(1, traitCollection.displayScale)
        let limit = underPressure ? 768 : 3072
        let side = min(limit, [160, 320, 512, 768, 1024, 1536, 2048, 2560, 3072].first { CGFloat($0) >= pixels } ?? 3072)
        let key = Key(side: side, paused: paused)
        guard running != key else { return }
        suspend()
        running = key
        if (paused || frameCount == 1), shownIndex != nil, shownSide == side { return }
        let token = generation, index = shownIndex ?? 0, count = frameCount
        let redraw = shownIndex == nil || shownSide != side
        let wait = remaining
        task = Task { @MainActor [weak self] in
            var current = index, total = count
            var due = CACurrentMediaTime() + wait
            if redraw {
                guard let frame = await source.frame(at: current, maxSide: side),
                      !Task.isCancelled, self?.generation == token else { return }
                self?.show(frame, side: side)
                total = frame.count; due = CACurrentMediaTime() + frame.delay
            }
            guard !key.paused, total > 1 else { return }
            while !Task.isCancelled, self?.generation == token {
                let next = (current + 1) % total
                self?.deadline = due
                // ImageIO completes ahead of the presentation deadline when possible.
                // One structured child means cancellation also cancels pending pre-decode.
                async let decoded = source.frame(at: next, maxSide: side)
                let delay = due - CACurrentMediaTime()
                if delay > 0 { do { try await Task.sleep(for: .seconds(delay)) } catch { return } }
                guard let frame = await decoded, !Task.isCancelled, self?.generation == token else { return }
                self?.show(frame, side: side); current = frame.index
                let now = CACurrentMediaTime()
                due = max(due + frame.delay, now + min(0.02, frame.delay))
            }
        }
    }
    private func show(_ frame: GIFDecodedFrame, side: Int) {
        imageView.image = UIImage(cgImage: frame.image); shownIndex = frame.index
        shownSide = side; frameCount = frame.count; remaining = frame.delay; deadline = nil
    }
    func stop() { suspend(); source = nil; shownIndex = nil; frameCount = 0; shownSide = 0; imageView.image = nil }
}
