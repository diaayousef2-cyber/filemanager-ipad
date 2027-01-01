import SwiftUI
import AVFoundation
import FileManagerCore

struct StageGroupPoster: Codable {
    var group: UUID
    var member: UUID
    var seconds: Double
    var photoArtwork: Data? = nil
}

struct MediaItemSnapshot: Codable {
    var id: UUID
    var source: UUID
    var playback: PreviewWorkspace
    var viewport: MediaViewport
    var fill: Bool
    var imagePaused: Bool
    var queue: [UUID]
    var playlistID: UUID?
    var groupPoster: StageGroupPoster? = nil
    /// The `FileKind` it was shown as, when its name says something else.
    var openedAs: String? = nil
}
/// The private library's media windows, sealed with the library when it locks and reopened with it.
struct MediaStageSnapshot: Codable {
    var items: [MediaItemSnapshot]
    var windows: [StageWindow]
    /// The documents beside them, but for the full-screen one.
    var documents: [StageDocumentSnapshot]? = nil
}

/// What Previous and Next move through. Never changed, only replaced, and handed on from item to item in a
/// window: a folder of 200,000 files is filtered once, not again for each file played.
@MainActor final class PlayQueue {
    let all: [ExplorerEntry]
    /// Of the library the item belongs to.
    private let library: [ExplorerEntry]
    private var sameKind: (kind: FileKind, entries: [ExplorerEntry])?
    private var places: [Bool: (id: String, index: Int?)] = [:]

    init(_ entries: [ExplorerEntry], privateLibrary: Bool) {
        all = entries
        library = entries.allSatisfy { ($0.vaultID != nil) == privateLibrary } ? entries : entries.filter { ($0.vaultID != nil) == privateLibrary }
    }
    /// An album plays everything in it; a folder goes on with the same kind of media.
    func entries(_ kind: FileKind, album: Bool) -> [ExplorerEntry] {
        if album { return library }
        if let sameKind, sameKind.kind == kind { return sameKind.entries }
        let entries = library.allSatisfy { $0.kind == kind } ? library : library.filter { $0.kind == kind }
        sameKind = (kind, entries); places[false] = nil
        return entries
    }
    func place(of id: String, _ kind: FileKind, album: Bool) -> Int? {
        let entries = entries(kind, album: album), last = places[album]
        if let last, last.id == id { return last.index }
        let index = QueuePlace.find(in: entries, near: last?.index ?? 0) { $0.id == id }
        places[album] = (id, index)
        return index
    }
}

/// One piece of media on the stage: its decoder or picture, its queue and how it is viewed.
/// `id` is its window's: an item that moves to the next file in its queue is replaced by a new
/// item with the same `id`, so the window stays where it is.
@MainActor final class MediaItem: ObservableObject, Identifiable {
    let id: UUID
    private(set) var file: OpenFile
    let playback: PlaybackController?
    @Published private(set) var list: PlayQueue
    var queue: [ExplorerEntry] {
        get { list.all }
        set { list = PlayQueue(newValue, privateLibrary: privateMedia); playback?.syncLoop() }
    }
    func eligibleQueue(album: Bool) -> [ExplorerEntry] { list.entries(kind, album: album) }
    func queuePosition(album: Bool) -> Int? { list.place(of: file.entry.id, kind, album: album) }
    /// Immutable provenance. A vanished album is not permission to edit the original file.
    let playlistID: UUID?
    @Published var viewport = MediaViewport() { didSet { if viewport.zoom > 1.2, oldValue.zoom <= 1.2 { sharpen() } } }
    /// Resistance shown while fingers pull past the zoom and pan limits; springs back to none.
    @Published var stretch = MediaStretch()
    /// Aspect fill instead of fit.
    @Published var fill = false
    /// Photos: the slideshow (or a GIF) is paused.
    @Published var imagePaused = false
    @Published private(set) var image: UIImage?
    @Published private(set) var gifSource: GIFFrameSource?
    @Published private(set) var imageSize = CGSize.zero
    @Published private(set) var error: String?
    /// A still for the shelf, made when the window is put away. Memory only.
    @Published private(set) var poster: UIImage?
    /// A saved group's durable (and private, when needed, sealed) cache slot.
    var groupPoster: StageGroupPoster?
    /// A saved shelf tile can display its cached poster without pinning a
    /// private reader or loading the metadata for its playback queue.
    var needsGroupSource = false
    var deferredQueue: [PlaylistReference]?
    var needsAlbumQueue = false
    var queueRequest = UUID()
    var groupSourceTask: Task<Void, Never>?
    var groupQueueTask: Task<Void, Never>?
    var queuedAdvance: (direction: Int, automatic: Bool)?
    var groupPosterEntry: ExplorerEntry? { groupPoster.map { file.entry.savedGroupIcon(group: $0.group, memberID: $0.member, at: $0.seconds, photoArtwork: $0.photoArtwork) } }
    var stageConnected = false
    var displayStarted: Bool { task != nil }
    /// Was playing when the stage hid it: plays again when it is back on screen.
    var resumeWhenShown = false
    var slideElapsed = 0.0
    /// Where in the window the item was opened from: its player grows out of there.
    var origin: UnitPoint?
    private var task: Task<Void, Never>?
    private var sharpTask: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    /// The longest side photos are decoded at: enough for a pane, and for one that fills the screen or is zoomed.
    private static let paneSide = 2048, fullSide = 4096
    private var decodedSide = 0
    private var wantsDetail = false
    private(set) var stopped = false

    init(id: UUID = UUID(), file: OpenFile, state: PreviewWorkspace, vault: VaultStore, list: PlayQueue, playlistID: UUID?, saved: MediaItemSnapshot? = nil) {
        self.id = id; self.file = file; self.list = list; self.playlistID = playlistID
        let storedLoop = playlistID == nil ? file.entry.annotation?.alwaysLoop : file.entry.albumAlwaysLoop
        var initial = state
        if saved == nil, initial.loop == nil, let storedLoop, storedLoop.persistable {
            initial.loop = storedLoop; initial.seconds = storedLoop.start
        }
        playback = [.video, .audio].contains(file.kind) ? PlaybackController(file: file, state: initial, vault: vault) : nil
        playback?.configurePersistentLoop(storedLoop)
        if let saved { viewport = saved.viewport.bounded; fill = saved.fill; imagePaused = saved.imagePaused; groupPoster = saved.groupPoster }
    }
    convenience init(id: UUID = UUID(), file: OpenFile, state: PreviewWorkspace, vault: VaultStore, queue: [ExplorerEntry], playlistID: UUID?, saved: MediaItemSnapshot? = nil) {
        self.init(id: id, file: file, state: state, vault: vault, list: PlayQueue(queue, privateLibrary: file.entry.vaultID != nil), playlistID: playlistID, saved: saved)
    }

    /// The file was renamed or moved. A decoder has it open and plays on; what opens it again finds the new place.
    func follow(_ entry: ExplorerEntry, at url: URL?) {
        objectWillChange.send()
        file.entry = entry; file.url = url ?? file.url
        playback?.file = file
    }

    var kind: FileKind { file.kind }
    var name: String { file.entry.displayedName }
    /// Without its extension, for headings.
    var title: String { (name as NSString).deletingPathExtension }
    var privateMedia: Bool { file.entry.vaultID != nil }
    /// Width ÷ height of what is shown, once known. Audio windows are wide enough for their controls.
    var aspect: Double? {
        if kind == .audio { return 16.0 / 9 }
        let size = playback?.videoSize ?? imageSize
        guard size.width > 0, size.height > 0 else { return nil }
        return Double(size.width / size.height)
    }
    /// A video, a running slideshow or an animating GIF.
    var running: Bool { playback?.playing ?? !imagePaused }
    /// Pausing means something: not for a single still photo.
    var pausable: Bool { playback != nil || gifSource != nil || playlistID != nil }

    func start() {
        guard task == nil, !stopped else { return }
        task = Task { [weak self] in
            guard let self else { return }
            if let playback { await playback.start(); return }
            do {
                if let refusal = file.refusal { throw FMError.unsupported(refusal) }
                if file.entry.ext.lowercased() == "gif" || file.forced && file.look?.ext == "gif" {
                    let source = GIFFrameSource(file: file)
                    guard let first = await source.frame(at: 0, maxSide: 320) else { throw FMError.invalidData }
                    try Task.checkCancellation(); guard !stopped else { return }
                    imageSize = first.canvasSize
                    if first.count > 1 {
                        poster = UIImage(cgImage: first.image); gifSource = source
                        return
                    }
                    // A single-frame GIF is a still, not a reason to run a display clock.
                }
                let side = wantsDetail ? Self.fullSide : Self.paneSide
                guard let decoded = await ThumbnailWorker.shared.image(file: file, dimension: side) else {
                    try Task.checkCancellation()
                    throw file.forced ? FMError.unsupported("This file holds no picture the app can read.") : FMError.invalidData
                }
                try Task.checkCancellation(); guard !stopped else { return }
                decodedSide = side
                imageSize = decoded.size; image = decoded
                if wantsDetail { sharpen() }
            } catch is CancellationError {} catch { if !Task.isCancelled && !stopped { self.error = error.localizedDescription } }
        }
    }

    /// A photo that fills the screen or is zoomed into is read again in full detail; the smaller one
    /// stays until then. A pane never holds more pixels than it can show.
    func sharpen() {
        guard kind == .image, !stopped else { return }
        wantsDetail = true
        guard let image, decodedSide < Self.fullSide, sharpTask == nil,
              // Smaller than asked for: the file has no more.
              max(image.size.width, image.size.height) * image.scale >= CGFloat(decodedSide) - 2 else { return }
        sharpTask = Task { [weak self] in
            guard let file = self?.file else { return }
            let decoded = await ThumbnailWorker.shared.image(file: file, dimension: Self.fullSide)
            guard let self, !Task.isCancelled, !self.stopped, self.image != nil else { return }
            self.decodedSide = Self.fullSide; self.sharpTask = nil
            if let decoded { self.image = decoded }
        }
    }

    /// A hidden still/GIF retains its aspect but not its full-resolution pixels,
    /// source data or active decoder. A later reveal starts one fresh request.
    func releaseHiddenImage() {
        guard kind == .image else { return }
        task?.cancel(); task = nil; sharpTask?.cancel(); sharpTask = nil; decodedSide = 0; wantsDetail = false
        image = nil; gifSource = nil; poster = nil; error = nil
    }

    func stop() {
        guard !stopped else { return }; stopped = true
        task?.cancel(); task = nil; sharpTask?.cancel(); sharpTask = nil; posterTask?.cancel(); posterTask = nil
        groupSourceTask?.cancel(); groupSourceTask = nil; groupQueueTask?.cancel(); groupQueueTask = nil; queuedAdvance = nil
        playback?.stop(); image = nil; gifSource = nil; poster = nil
    }

    /// Pauses; returns whether it was running.
    @discardableResult func pause() -> Bool {
        let was = playback?.stateSnapshot().wasPlaying ?? !imagePaused
        if let playback { playback.pause(user: false) } else { imagePaused = true }
        return was
    }
    func resume() {
        if let playback { playback.play(user: false) } else { imagePaused = false }
    }

    /// The current frame, small, for the shelf, with the picture's edits.
    func makePoster() {
        guard !stopped, displayStarted, kind == .video, let playback, !playback.streamed || playback.usingVLC else { return }
        let seconds = playback.seconds, edits = playback.edits, file = self.file
        let asset = !playback.usingVLC || playback.applePlayable ? playback.asset : nil
        guard asset != nil || playback.usingVLC else { return }
        posterTask?.cancel()
        posterTask = Task { [weak self] in
            guard let plain = await VideoStill.image(of: file, asset: asset, at: seconds, maxSide: 320), !Task.isCancelled else { return }
            let frame = edits.visualIdentity ? plain : (try? await BackgroundWork.run { try VideoRendering.edited(plain, edits: edits, maxSide: 320) }) ?? plain
            guard let self, !Task.isCancelled, !self.stopped else { return }
            self.poster = UIImage(cgImage: frame)
        }
    }

    func snapshot() -> MediaItemSnapshot? {
        guard let source = file.entry.vaultID else { return nil }
        var state = playback?.stateSnapshot() ?? PreviewWorkspace()
        if resumeWhenShown { state.wasPlaying = true }
        return MediaItemSnapshot(id: id, source: source, playback: state, viewport: viewport.bounded, fill: fill, imagePaused: !resumeWhenShown && imagePaused,
                                 queue: playlistID == nil ? (deferredQueue?.compactMap(\.item) ?? Array(queue.prefix(5_000)).compactMap(\.vaultID)) : [], playlistID: playlistID, groupPoster: groupPoster, openedAs: file.openedAs?.rawValue)
    }
}
