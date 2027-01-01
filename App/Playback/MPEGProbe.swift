import Foundation
import VLCKit
import FileManagerCore

extension OpenFile {
    /// Nil for anything but an MPEG recording, whatever its name says. Without `timing` bare video has no length yet.
    @MainActor func mpegInfo(timing: Bool = true) async -> MPEGInfo? {
        guard kind == .video, url != nil || reader != nil, !SavedStream.isPlaylist(mediaName) else { return nil }
        return await MPEGMetadata.shared.info(self, timing: timing)
    }

    /// VLC's own readers do. Its program stream reader seeks by the share of the bytes, counted from a clock that it
    /// takes to begin at zero; bare video has neither length nor seeks; and a transport stream is searched by time
    /// only in a plain file, up to half a second off and often standing still there. FFmpeg's readers, which VLC has
    /// too, search all three by time, once the clock is one.
    func vlcReads(_ mpeg: MPEGInfo) -> Bool {
        switch mpeg.kind {
        case .elementary: false
        case .program: mpeg.pieces.isEmpty
        case .transport: mpeg.pieces.isEmpty || mpeg.programs > 1
        }
    }

    /// The file as VLC media, and the stream it reads where that is not the plain file.
    func vlcMedia(_ mpeg: MPEGInfo?) -> (media: VLCMedia?, stream: MediaInputStream?) {
        let mpeg = mpeg.flatMap { vlcReads($0) ? nil : $0 }, shifted = mpeg.flatMap { $0.pieces.isEmpty ? nil : $0 }
        let stream = reader.map { MediaInputStream(reader: $0, mpeg: shifted) }
            ?? shifted.flatMap { info in url.flatMap { try? MediaInputStream(url: $0, mpeg: info) } }
        // FFmpeg looks for a transport stream's last timestamp from its end: without a size every seek lands at the start.
        let media = stream.map { (mpeg?.kind == .transport ? VLCMedia.sized($0) : nil) ?? VLCMedia(stream: $0) }
            ?? url.flatMap { VLCMedia(url: $0) }
        if let mpeg {
            media?.addOption(":demux=avformat")
            // Named, since it would otherwise be guessed from the first two kilobytes.
            media?.addOption(":avformat-format=" + (mpeg.kind == .program ? "mpeg" : mpeg.kind == .transport ? "mpegts" : "mpegvideo"))
        }
        return (media, stream)
    }
}

extension VLCMedia {
    private typealias Open = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<UInt64>?) -> CInt
    private typealias Read = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int) -> Int
    private typealias Seek = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> CInt
    private typealias Close = @convention(c) (UnsafeMutableRawPointer?) -> Void
    /// `libvlc_media_open_cbs`, version 0. VLC keeps the address, so it stays for good.
    private struct Callbacks { var version: UInt32 = 0; var open: Open; var read: Read; var seek: Seek; var close: Close }
    nonisolated(unsafe) private static let callbacks: UnsafeMutablePointer<Callbacks> = {
        func from(_ opaque: UnsafeMutableRawPointer) -> MediaInputStream { Unmanaged.fromOpaque(opaque).takeUnretainedValue() }
        let all = UnsafeMutablePointer<Callbacks>.allocate(capacity: 1)
        all.initialize(to: Callbacks(open: { opaque, data, size in
            guard let opaque else { return -1 }
            let stream = from(opaque)
            data?.pointee = opaque; size?.pointee = stream.size
            if stream.streamStatus == .notOpen { stream.open() }
            guard stream.streamStatus == .open else { return -1 }
            // VLC may read on while its media goes away.
            _ = Unmanaged.passUnretained(stream).retain()
            return 0
        }, read: { opaque, buffer, count in
            guard let opaque, let buffer else { return -1 }
            return from(opaque).read(buffer, maxLength: count)
        }, seek: { opaque, offset in
            guard let opaque else { return -1 }
            return from(opaque).setProperty(NSNumber(value: offset), forKey: .fileCurrentOffsetKey) ? 0 : -1
        }, close: { opaque in
            guard let opaque else { return }
            from(opaque).close(); Unmanaged<MediaInputStream>.fromOpaque(opaque).release()
        }))
        return all
    }()
    nonisolated(unsafe) private static var streamKey: UInt8 = 0

    /// What `VLCMedia(stream:)` makes, but VLC is told how long the stream is: VLCKit always calls that unknown.
    /// Nil if VLCKit no longer has what this needs.
    static func sized(_ stream: MediaInputStream) -> VLCMedia? {
        typealias New = @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer) -> OpaquePointer?
        typealias Release = @convention(c) (OpaquePointer) -> Void
        typealias Wrap = @convention(c) (AnyClass, Selector, OpaquePointer) -> Unmanaged<VLCMedia>?
        let anywhere = UnsafeMutableRawPointer(bitPattern: -2), wrap = NSSelectorFromString("mediaWithLibVLCMediaDescriptor:")
        guard let new = dlsym(anywhere, "libvlc_media_new_callbacks"), let release = dlsym(anywhere, "libvlc_media_release"),
              let method = class_getClassMethod(VLCMedia.self, wrap),
              let made = unsafeBitCast(new, to: New.self)(callbacks, Unmanaged.passUnretained(stream).toOpaque()) else { return nil }
        // The media object holds it from here on, and the stream with it.
        defer { unsafeBitCast(release, to: Release.self)(made) }
        guard let media = unsafeBitCast(method_getImplementation(method), to: Wrap.self)(VLCMedia.self, wrap, made)?.takeUnretainedValue() else { return nil }
        objc_setAssociatedObject(media, &streamKey, stream, .OBJC_ASSOCIATION_RETAIN)
        return media
    }

    /// Width to height of one point of the picture, once VLC knows its tracks.
    var pointShape: Double? {
        guard let video = tracksInformation.lazy.compactMap(\.video).first, video.sourceAspectRatio > 0, video.sourceAspectRatioDenominator > 0 else { return nil }
        let shape = Double(video.sourceAspectRatio) / Double(video.sourceAspectRatioDenominator)
        return (0.125...8).contains(shape) ? shape : nil
    }
}

/// Only numeric metadata survives a probe. Never retain the file, reader or sample bytes.
@MainActor final class MPEGMetadata {
    static let shared = MPEGMetadata()
    private final class Sample: Sendable {
        /// Nil: read, and not an MPEG recording.
        let info: MPEGInfo?
        let timed: Bool
        init(_ info: MPEGInfo?, timed: Bool) { self.info = info; self.timed = timed || info?.kind != .elementary }
    }
    private let samples = NSCache<NSString, Sample>()
    private let jobs = SharedJobs<Sample>()
    private var generation = UUID()

    init() { samples.countLimit = 512 }

    func purge() {
        generation = UUID()
        jobs.cancelAll()
        samples.removeAllObjects()
    }

    struct Disk: Sendable {
        let store: ThumbnailStore
        let writer: ThumbnailWriter
        let slot: ThumbnailSlot
        let space: ThumbnailSpace
        let owner: ThumbnailOwner

        @MainActor init?(_ file: OpenFile, epoch: UUID) {
            let entry = file.entry
            guard !entry.inTrash else { return nil }
            let loader = ThumbnailLoader.shared
            if entry.vaultID != nil || file.reader != nil {
                guard let id = entry.storage, let session = file.mpegSession,
                      let sealer = loader.sealer, sealer.session == session.vault else { return nil }
                space = .sealed(sealer.value)
                slot = ThumbnailSlot(item: ThumbnailLoader.item(entry), slot: "mpeg2",
                    variant: "\(id)|\(entry.size)|\(entry.modified.timeIntervalSinceReferenceDate)")
            } else {
                guard entry.publicIdentity != nil else { return nil }
                space = .shared
                slot = ThumbnailSlot(item: ThumbnailLoader.item(entry), slot: "mpeg2",
                    variant: ThumbnailLoader.key(entry, session: epoch))
            }
            store = loader.store
            writer = loader.writer
            owner = ThumbnailName(entry, file.mpegSession?.presentation ?? epoch).owner
        }

        init(store: ThumbnailStore, writer: ThumbnailWriter, slot: ThumbnailSlot, space: ThumbnailSpace, owner: ThumbnailOwner) {
            self.store = store; self.writer = writer; self.slot = slot; self.space = space; self.owner = owner
        }
    }

    func info(_ file: OpenFile, timing: Bool) async -> MPEGInfo? {
        let epoch = generation
        let key = ThumbnailLoader.key(file.entry, session: file.mpegSession?.presentation ?? epoch)
        guard !Task.isCancelled else { return nil }
        if let hit = samples.object(forKey: key as NSString), !timing || hit.timed { return hit.info }
        return await lookup(key, timing: timing, disk: Disk(file, epoch: epoch)) { timed in
            try await BackgroundWork.run {
                let bytes = try FileBytes(file)
                return try MPEGInfo.probe(size: bytes.size, timing: timed, read: bytes.read)
            }
        }
    }

    func lookup(_ key: String, timing: Bool, disk: Disk? = nil, load: @escaping @Sendable (Bool) async throws -> MPEGInfo?) async -> MPEGInfo? {
        let epoch = generation
        // A thumbnail can join a duration probe. If the thumbnail started first, only
        // upgrade once, and never treat timestamps from a short prefix as the duration.
        for _ in 0..<2 {
            guard !Task.isCancelled, epoch == generation else { return nil }
            if let hit = samples.object(forKey: key as NSString), !timing || hit.timed { return hit.info }
            let sample = await jobs.value(key) { [weak self] in
                if let disk, let cached = try? await BackgroundWork.run({ () -> MPEGInfo? in
                    guard let parts = disk.store.read(disk.slot, in: disk.space, byteLimit: 65_536),
                          parts.count == 1 else { return nil }
                    return MPEGInfo(cached: parts[0])
                }) {
                    guard !Task.isCancelled, let self, self.generation == epoch else { return nil }
                    let hit = Sample(cached, timed: true)
                    self.samples.setObject(hit, forKey: key as NSString)
                    return hit
                }
                guard !Task.isCancelled else { return nil }
                let info: MPEGInfo?
                do { info = try await load(timing) } catch { return nil }
                guard !Task.isCancelled, let self, self.generation == epoch else { return nil }
                let result = Sample(info, timed: timing)
                self.samples.setObject(result, forKey: key as NSString)
                if let disk, let data = info?.cacheData {
                    disk.writer.addMetadata(data, key: disk.slot, space: disk.space, owner: disk.owner)
                }
                return result
            }
            guard let sample, epoch == generation else { return nil }
            if !timing || sample.timed { return sample.info }
        }
        return nil
    }
}
