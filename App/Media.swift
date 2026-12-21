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
    @State private var image: UIImage?
    @State private var frames: FrameSet?
    /// What `image` or `frames` really show (variant and size); nil for the placeholder. A new
    /// choice for the same file keeps the old picture on screen until the new one is ready.
    @State private var shown: String?
    @State private var representedSource: String
    private var source: String { ThumbnailLoader.sourceIdentity(entry, session: style.session) }
    private var wantsLive: Bool { style.allowLiveThumbnails && ThumbnailLoader.live(entry) }
    private var presentationVisible: Bool { parentVisible && style.presentationVisible }
    init(entry: ExplorerEntry, style: TileStyle, model: AppModel, symbolSize: CGFloat = 38) {
        self.entry = entry; self.style = style; self.model = model; self.symbolSize = symbolSize
        let seed: ThumbnailSeed = style.obscured ? .empty : ThumbnailLoader.shared.seed(entry, bucket: style.bucket, session: style.session, allowLive: style.allowLiveThumbnails)
        _representedSource = State(initialValue: ThumbnailLoader.sourceIdentity(entry, session: style.session))
        _shown = State(initialValue: seed.complete ? Self.shownKey(entry, style) : nil)
        _frames = State(initialValue: seed.frames)
        _image = State(initialValue: seed.image)
    }
    var body: some View {
        // The rectangle takes exactly the space offered; pictures fill it as an overlay, so a
        // picture of another shape never grows the tile past its cell.
        Rectangle().fill(Design.color(entry.kind).opacity(0.08).gradient)
            .overlay { picture }
            .clipped()
            .task(id: TaskKey(item: ThumbnailLoader.item(entry), variant: ThumbnailLoader.variant(entry), bucket: style.bucket, session: style.session, obscured: style.obscured, live: style.allowLiveThumbnails, visible: presentationVisible)) { await load() }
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
    private struct TaskKey: Equatable { let item: String; let variant: String; let bucket: Int; let session: UUID; let obscured: Bool; let live: Bool; let visible: Bool }
    private static func shownKey(_ entry: ExplorerEntry, _ style: TileStyle) -> String {
        ThumbnailLoader.item(entry) + "|" + ThumbnailLoader.variant(entry) + "|\(style.bucket)|" + style.session.uuidString + "|\(style.allowLiveThumbnails)"
    }
    private func load() async {
        guard !style.obscured, ThumbnailLoader.supports(entry) else { image = nil; frames = nil; shown = nil; return }
        // A full-screen movie/browser should not only pause the clock, it
        // should release this tile's interest in expensive frame extraction.
        guard presentationVisible, !Task.isCancelled else { return }
        let wanted = Self.shownKey(entry, style), requestedSource = source
        let loader = ThumbnailLoader.shared
        if representedSource != requestedSource {
            representedSource = requestedSource
            shown = nil; frames = nil
            image = loader.placeholder(entry, session: style.session)
        }
        guard shown != wanted else { return }
        let seed = loader.seed(entry, bucket: style.bucket, session: style.session, allowLive: style.allowLiveThumbnails)
        if seed.complete {
            frames = seed.frames; image = seed.image; shown = wanted; return
        }
        if let preview = seed.image { image = preview; frames = nil }
        if wantsLive, let set = await loader.frames(for: entry, bucket: style.bucket, model: model) {
            guard !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID else { return }
            frames = set; image = nil; shown = wanted
            return
        }
        guard !Task.isCancelled, let made = await loader.image(for: entry, bucket: style.bucket, model: model),
              !Task.isCancelled, representedSource == requestedSource, style.session == model.presentationID else { return }
        image = made; frames = nil; shown = wanted
    }
}

/// A video's length on its tile, read once from the file header (shared with sorting by length).
struct LengthLabel: View {
    let entry: ExplorerEntry
    let session: UUID
    let model: AppModel
    @State private var seconds: Double?
    var body: some View {
        Group { if let seconds { Text(PlayerTime.text(seconds)).monospacedDigit() } }
            .task(id: ThumbnailLoader.key(entry, session: session)) {
                seconds = entry.duration ?? DurationStore.shared.cached(entry, session: session)
                if seconds == nil {
                    let duration = await DurationStore.shared.duration(for: entry, model: model)
                    if !Task.isCancelled, session == model.presentationID { seconds = duration }
                }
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
        TileImage(entry: artwork ?? entry, style: style, model: model)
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
                    if entry.kind == .video { Image(systemName: "play.fill"); LengthLabel(entry: entry, session: style.session, model: model) }
                }
                .font(.system(size: 10, weight: .bold)).foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 2)
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small - 2, style: .continuous))
    }
    private var standard: some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            TileImage(entry: artwork ?? entry, style: style, model: model)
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
    init(reader: CryptoReader, name: String) {
        self.reader = reader
        let ext = (name as NSString).pathExtension.lowercased()
        type = UTType(filenameExtension: ext)?.identifier ?? UTType.data.identifier
        asset = AVURLAsset(url: URL(string: "fm-encrypted://local/asset.\(ext)")!)
        super.init(); asset.resourceLoader.setDelegate(self, queue: queue)
    }
    /// One request AVFoundation is waiting on, served a slice at a time.
    private final class Job {
        let request: AVAssetResourceLoadingRequest
        var offset: UInt64
        let end: UInt64
        var served: UInt64 = 0
        init(request: AVAssetResourceLoadingRequest, offset: UInt64, end: UInt64) { self.request = request; self.offset = offset; self.end = end }
    }
    /// Newest last. The request served least goes first: a new request (after a seek, or the copy
    /// playing now asking for its next bytes) is answered at once, and long read-aheads (several
    /// copies of a looping file read ahead together) share what is left instead of starving it.
    private var jobs: [Job] = []
    private var serving = false
    /// What one request may put into AVFoundation's buffers before it has to ask for more.
    private static let requestLimit: UInt64 = 24 * 1_048_576

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest { info.contentType = type; info.contentLength = Int64(reader.size); info.isByteRangeAccessSupported = true }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let offset = UInt64(max(0, max(data.currentOffset, data.requestedOffset)))
        // AVFoundation opens a movie by asking for all of it ("to the end"), however large it is.
        let end = data.requestsAllDataToEndOfResource ? reader.size : min(reader.size, UInt64(max(0, data.requestedOffset)) + UInt64(max(0, data.requestedLength)))
        guard offset <= end else { request.finishLoading(with: FMError.invalidData); return true }
        jobs.append(Job(request: request, offset: offset, end: end))
        if !serving { serving = true; queue.async { self.serve() } }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        jobs.removeAll { $0.request === request }
    }

    /// Sends one slice, then gives the queue back, so a cancelled request or a seek gets in between.
    private func serve() {
        guard var job = jobs.last else { serving = false; return }
        for candidate in jobs.reversed() where candidate.served < job.served { job = candidate }
        // Read-ahead is paced: the player cancels it once it has enough, and needs a moment to say so.
        defer { queue.asyncAfter(deadline: .now() + .milliseconds(job.served > 6 * 1_048_576 ? 6 : 0)) { self.serve() } }
        func finish(_ error: Error?) {
            jobs.removeAll { $0 === job }
            guard !job.request.isCancelled else { return }
            if let error { job.request.finishLoading(with: error) } else { job.request.finishLoading() }
        }
        guard !job.request.isCancelled, job.offset < job.end, let data = job.request.dataRequest else { finish(nil); return }
        do {
            // Up to the next record boundary, so no record is decrypted twice.
            let chunk = UInt64(CryptoReader.chunkSize)
            let bytes = try reader.read(offset: job.offset, count: Int(min(chunk - job.offset % chunk, job.end - job.offset)))
            guard !bytes.isEmpty else { throw FMError.invalidData }
            data.respond(with: bytes)
            job.offset += UInt64(bytes.count); job.served += UInt64(bytes.count)
            if job.offset >= job.end || job.served >= Self.requestLimit { finish(nil) }
        } catch { finish(error) }
    }
}

struct FilePreview: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    @State private var bytes: Data?
    @State private var text = ""
    @State private var original = ""
    @State private var baseline: Data?
    @State private var baselineIdentity: PublicFileIdentity?
    @State private var saving = false
    @State private var error: String?
    @State private var loaded = false
    @State private var tempURL: URL?
    @State private var allowTemp = false
    @State private var leaving = false
    @State private var materializeTask: Task<Void, Never>?
    @State private var materializing = false
    var body: some View {
        NavigationStack {
            Group {
                if file.entry.kind == .pdf, let bytes { PDFViewRepresentable(data: bytes) }
                else if file.entry.kind == .text, loaded { TextEditor(text: $text).font(.system(.body, design: .monospaced)).padding(8).accessibilityIdentifier("editor.text").disabled(file.entry.inTrash) }
                else if file.entry.kind == .html, let bytes { OfflineHTML(data: bytes) }
                else if file.entry.kind == .archive { ArchiveView(file: file) }
                else if file.entry.kind == .document, let url = tempURL ?? file.url { QuickLookView(url: url) }
                else if let error { ContentUnavailableView("Preview unavailable", systemImage: file.entry.kind.symbol, description: Text(error)) }
                else { ProgressView("Opening…") }
            }
            .navigationTitle(file.entry.displayedName).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { if text != original { leaving = true } else { model.closePreview() } }.disabled(saving) }
                ToolbarItemGroup(placement: .primaryAction) {
                    if file.entry.kind == .text { Button("Save", action: save).disabled(file.entry.inTrash || !loaded || saving || baseline == nil || text == original) }
                    if file.reader != nil && file.entry.kind == .document && tempURL == nil { Button("System preview") { allowTemp = true }.disabled(materializing) }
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
        .onDisappear { model.previewDisappeared(file); materializeTask?.cancel(); bytes = nil; text = ""; original = ""; baseline = nil; baselineIdentity = nil; removeTemp() }
    }
    @MainActor private func load() async {
        do {
            switch file.entry.kind {
            case .pdf, .html:
                bytes = try await BackgroundWork.run { [file] in try file.data(limit: DeviceBudget.documentBytes) }
            case .text:
                let loadedDocument = try await BackgroundWork.run { [file] in
                    let identity = file.url.flatMap(PublicFileIdentity.read)
                    let data = try file.data(limit: 8 * 1_048_576)
                    guard file.url.flatMap(PublicFileIdentity.read) == identity else { throw FMError.conflict }
                    return (data, Checksum.sha256(data), identity)
                }
                guard let decoded = String(data: loadedDocument.0, encoding: .utf8) ?? String(data: loadedDocument.0, encoding: .utf16) else { throw FMError.unsupported("The text encoding is not UTF-8 or UTF-16. Export to open in another editor.") }
                try Task.checkCancellation()
                guard model.opened?.id == file.id else { return }
                let workspace = model.previewWorkspace
                baseline = workspace.note != nil ? workspace.noteBaseline ?? loadedDocument.1 : loadedDocument.1
                baselineIdentity = workspace.note != nil ? workspace.noteIdentity ?? loadedDocument.2 : loadedDocument.2
                original = decoded; text = workspace.note ?? decoded; loaded = true
            case .document:
                if file.url == nil { error = "Office and other system document previews require a protected temporary copy. Tap System preview to create one." }
            default: break
            }
        } catch { self.error = error.localizedDescription }
    }
    @MainActor private func save() {
        guard !saving, !file.entry.inTrash, let expected = baseline else { return }
        let content = text, identity = baselineIdentity, token = model.epoch
        saving = true
        model.startJob("Saving " + file.entry.name, symbol: "square.and.arrow.down", weight: .light,
                       onError: { failure in
            error = (failure as? FMError) == .conflict
                ? "The original changed while you were editing. Your draft is still here; copy it or reopen the original before replacing it."
                : failure.localizedDescription
        }, cleanup: { saving = false }) { _ in
            var rebound: (PublicFileIdentity, PublicFileIdentity)?
            if let id = file.entry.vaultID { try await model.vault.saveText(id, text: content, expectedDigest: expected) }
            else if let path = file.entry.publicPath {
                let (old, new) = try await model.publicStore.writeText(content, path: path, expectedDigest: expected, expectedIdentity: identity)
                baselineIdentity = new
                if let old, let new, old != new { rebound = (old, new) }
            }
            let digest = Checksum.sha256(Data(content.utf8))
            if token == model.epoch, model.opened?.id == file.id {
                original = content; baseline = digest
                if let new = baselineIdentity { model.opened?.entry.publicIdentity = new }
                model.previewWorkspace.note = text == content ? nil : text
                model.previewWorkspace.noteBaseline = text == content ? nil : digest
                model.previewWorkspace.noteIdentity = text == content ? nil : baselineIdentity
            }
            // The bytes already committed; a metadata conflict must not report
            // that the document itself failed to save.
            if let path = file.entry.publicPath, let (old, new) = rebound {
                do { try await model.rebindPublicAlbumOriginal(path: path, from: old, to: new) }
                catch { if token == model.epoch { model.notice = "Saved the document, but an album shortcut needs relinking." } }
            }
        }
    }
    @MainActor private func materialize() async {
        guard !materializing, tempURL == nil else { return }
        materializing = true
        defer { materializing = false }
        var unfinished: URL?
        defer { if let unfinished { try? FileManager.default.removeItem(at: unfinished) } }
        do {
            guard let reader = file.reader else { return }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Preview/" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            unfinished = directory
            let destination = directory.appendingPathComponent(file.entry.name)
            try await BackgroundWork.run {
                guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { throw FMError.invalidData }
                let output = try FileHandle(forWritingTo: destination); defer { try? output.close() }
                do {
                    var cursor: UInt64 = 0
                    while cursor < reader.size { try Task.checkCancellation(); let data = try reader.read(offset: cursor, count: CryptoReader.chunkSize); try output.write(contentsOf: data); cursor += UInt64(data.count) }
                } catch { try? FileManager.default.removeItem(at: directory); throw error }
            }
            guard model.inVault else { try? FileManager.default.removeItem(at: directory); return }
            tempURL = destination
            unfinished = nil
        } catch { self.error = error.localizedDescription }
    }
    private func removeTemp() { if let tempURL { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }; tempURL = nil }
}

struct PDFViewRepresentable: UIViewRepresentable {
    var data: Data
    func makeUIView(context: Context) -> PDFView { let view = PDFView(); view.autoScales = true; view.displayMode = .singlePageContinuous; view.document = PDFDocument(data: data); return view }
    func updateUIView(_ uiView: PDFView, context: Context) {}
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
    let data: Data
    var paused = false
    func makeUIView(context: Context) -> GIFSurface { let view = GIFSurface(); view.set(data); view.setPaused(paused); return view }
    func updateUIView(_ uiView: GIFSurface, context: Context) { uiView.setPaused(paused) }
    static func dismantleUIView(_ uiView: GIFSurface, coordinator: ()) { uiView.stop() }
}
@MainActor private final class GIFDisplayProxy: NSObject {
    weak var owner: GIFSurface?
    init(owner: GIFSurface) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { if let owner { owner.tick(link) } else { link.invalidate() } }
}
final class GIFSurface: UIView {
    private let imageView = UIImageView()
    private var source: CGImageSource?
    private var link: CADisplayLink?
    private var index = 0
    private var nextFrame: CFTimeInterval = 0
    private var paused = false
    override init(frame: CGRect) { super.init(frame: frame); imageView.contentMode = .scaleAspectFit; addSubview(imageView); backgroundColor = .black }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews(); imageView.frame = bounds }
    func set(_ data: Data) {
        stop(); index = 0; nextFrame = 0
        source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        if let source, CGImageSourceGetCount(source) > 0,
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048] as CFDictionary) { imageView.image = UIImage(cgImage: image) }
        if window != nil { startLink() }
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { link?.invalidate(); link = nil } else { startLink() }
    }
    private func startLink() {
        guard link == nil, let source, CGImageSourceGetCount(source) > 0 else { return }
        link = CADisplayLink(target: GIFDisplayProxy(owner: self), selector: #selector(GIFDisplayProxy.tick(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20); link?.add(to: .main, forMode: .common); link?.isPaused = paused
    }
    fileprivate func tick(_ display: CADisplayLink) {
        guard display.timestamp >= nextFrame, let source, CGImageSourceGetCount(source) > 0 else { return }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048]
        if let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) { imageView.image = UIImage(cgImage: cg) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        nextFrame = display.timestamp + max(0.02, delay); index = (index + 1) % CGImageSourceGetCount(source)
    }
    func setPaused(_ value: Bool) { paused = value; link?.isPaused = value }
    func stop() { link?.invalidate(); link = nil; source = nil; imageView.image = nil }
}

