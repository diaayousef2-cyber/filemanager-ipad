import UIKit
import AVFoundation
import QuickLookThumbnailing
import FileManagerCore

/// Reading a thumbnail from disk, or making it from the file.
extension ThumbnailLoader {
    func space(private isPrivate: Bool, model: AppModel) async -> ThumbnailSpace? {
        guard isPrivate else { return .shared }
        guard model.inVault, let session = model.privateAlbumSession else { return nil }
        if let sealer, sealer.session == session { return .sealed(sealer.value) }
        guard let made = try? await model.vault.thumbnailSealer(session: session), model.inVault, session == model.privateAlbumSession else { return nil }
        sealer = (session, made)
        return .sealed(made)
    }

    struct Poster: @unchecked Sendable {
        let picture: CGImage
        let duration: Double?
        init?(_ picture: CGImage?, _ duration: Double? = nil) {
            guard let picture else { return nil }
            self.picture = picture; self.duration = duration
        }
    }
    struct Loop: @unchecked Sendable { let pictures: [CGImage]; let duration: Double? }

    func makeImage(_ entry: ExplorerEntry, _ name: ThumbnailName, bucket: Int, model: AppModel, session: UUID, ticket: UUID, urgent: Bool) async -> UIImage? {
        guard session == model.presentationID, let space = await space(private: entry.vaultID != nil, model: model),
              session == model.presentationID, !Task.isCancelled else { return nil }
        let disk = name.disk(.still(bucket)), key = name.memory(.still(bucket)), store = store
        var rendered = try? await decodeGate.run(ticket: ticket, bytes: ThumbnailAdmission.pixelBytes(side: ThumbnailPlan.buckets.last ?? bucket, frames: 1), urgent: urgent) {
            try await BackgroundWork.run {
                if let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: 1)),
                   let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
                   let hit = ThumbnailCodec.decode(packet.frames[0], side: bucket) { return Poster(hit, packet.duration) }
                // A larger cached square already contains all the detail needed for
                // this cell. Reuse it without rendering the source or writing another slot.
                for larger in ThumbnailPlan.buckets where larger > bucket {
                    try Task.checkCancellation()
                    var candidate = disk; candidate.slot = "s" + String(larger)
                    if let parts = store.read(candidate, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: larger, frames: 1)),
                       let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
                       let hit = ThumbnailCodec.decode(packet.frames[0], side: larger) {
                        return Poster(SquareRenderer.render(hit, crop: nil, side: bucket), packet.duration)
                    }
                }
                return nil as Poster?
            }
        }
        if rendered == nil, !Task.isCancelled {
            var opened = false
            rendered = await Self.withFile(entry, model: model, session: session, ticket: ticket, urgent: urgent) { file in opened = true; return await Self.renderStill(file, bucket: bucket) }
            if rendered == nil, opened, entry.kind == .video, !Task.isCancelled {
                rendered = await withVLC(entry, model: model, session: session, ticket: ticket, urgent: urgent) { file in
                    // Its length is not known: a moment in, or the beginning of a very short film.
                    for time in entry.thumbnail.map({ [$0.start] }) ?? [6, 0] {
                        if let frame = await Self.vlcFrames(file, at: [time], crop: entry.thumbnail?.crop, side: bucket).first { return Poster(frame) }
                    }
                    return nil
                }
            }
            if !Task.isCancelled, session == model.presentationID {
                if let rendered { writer.add(key, .init(key: disk, space: space, frames: [rendered.picture], duration: rendered.duration, owner: name.owner)) }
                else if opened { noteFailure(key) }
            }
        }
        guard let rendered, !Task.isCancelled, session == model.presentationID else { return nil }
        if let seconds = rendered.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
        let picture = rendered.picture, image = UIImage(cgImage: picture)
        images.setObject(image, forKey: key as NSString, cost: picture.bytesPerRow * picture.height)
        rememberPlaceholder(picture, name)
        return image
    }

    func makeFrames(_ entry: ExplorerEntry, _ name: ThumbnailName, bucket: Int, model: AppModel, session: UUID, ticket: UUID) async -> FrameSet? {
        guard let choice = entry.thumbnail, choice.mode == .live else { return nil }
        guard session == model.presentationID, let space = await space(private: entry.vaultID != nil, model: model),
              session == model.presentationID, !Task.isCancelled else { return nil }
        let disk = name.disk(.live(bucket)), key = name.memory(.live(bucket)), store = store
        let bytes = ThumbnailAdmission.pixelBytes(side: bucket, frames: choice.frames)
        var loop = try? await decodeGate.run(ticket: ticket, bytes: bytes, urgent: true) {
            try await BackgroundWork.run { () throws -> Loop? in
                guard let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: choice.frames)),
                      let packet = ThumbnailPacket(parts: parts, expectedFrames: choice.frames) else { return nil }
                var pictures: [CGImage] = []
                pictures.reserveCapacity(packet.frames.count)
                for part in packet.frames {
                    try Task.checkCancellation()
                    guard let frame = ThumbnailCodec.decode(part, side: bucket) else { return nil }
                    pictures.append(frame)
                }
                return Loop(pictures: pictures, duration: packet.duration)
            }
        }
        if loop == nil, !Task.isCancelled {
            let gate = decodeGate
            var opened = false
            loop = await Self.withFile(entry, model: model, session: session, ticket: ticket, urgent: true) { file in
                opened = true
                return try? await gate.run(ticket: ticket, bytes: bytes, urgent: true) {
                    await Self.renderFrames(file, choice: choice, bucket: bucket)
                }
            }
            if loop == nil, opened, !Task.isCancelled {
                loop = await withVLC(entry, model: model, session: session, ticket: ticket, urgent: true) { file in
                    let times = LiveFramePlan.times(start: choice.start, end: choice.end, count: choice.frames, duration: nil)
                    let frames = await Self.vlcFrames(file, at: times, crop: choice.crop, side: bucket)
                    return frames.count == times.count ? Loop(pictures: frames, duration: nil) : nil
                }
            }
            if !Task.isCancelled, session == model.presentationID {
                if let loop { writer.add(key, .init(key: disk, space: space, frames: loop.pictures, duration: loop.duration, owner: name.owner)) }
                else if opened { noteFailure(key) }
            }
        }
        guard let loop, loop.pictures.count >= LiveFramePlan.minimumFrames, !Task.isCancelled, session == model.presentationID else { return nil }
        if let seconds = loop.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
        let pictures = loop.pictures
        let frames = await BackgroundWork.optional { FrameSet.compact(pictures, side: bucket) } ?? pictures
        guard !Task.isCancelled, session == model.presentationID else { return nil }
        let set = FrameSet(frames: frames, interval: LiveFramePlan.interval(start: choice.start, end: choice.end, count: frames.count))
        flipbooks.setObject(set, forKey: key as NSString, cost: set.cost)
        rememberPlaceholder(frames[0], name)
        return set
    }

    private func rememberPlaceholder(_ picture: CGImage, _ name: ThumbnailName) {
        let key = name.whole as NSString
        guard placeholders.object(forKey: key) == nil, let tiny = SquareRenderer.render(picture, crop: nil, side: 48) else { return }
        placeholders.setObject(UIImage(cgImage: tiny), forKey: key, cost: tiny.bytesPerRow * tiny.height)
    }

    /// Opens the file for the duration of `body`, inside the thumbnail gate.
    private static func withFile<T>(_ entry: ExplorerEntry, model: AppModel, session: UUID, ticket: UUID, urgent: Bool, _ body: (OpenFile) async -> T?) async -> T? {
        do { try await ThumbnailGate.shared.acquire(ticket: ticket, urgent: urgent) } catch { return nil }
        defer { Task { await ThumbnailGate.shared.release() } }
        guard !Task.isCancelled, session == model.presentationID, let file = try? await model.open(entry) else { return nil }
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        guard !Task.isCancelled, session == model.presentationID else { return nil }
        return await body(file)
    }

    /// A video Apple's decoder does not read: VLC takes the frames, one file at a time. The picture of the person's
    /// choice, then, for formats of every kind.
    private func withVLC<T: Sendable>(_ entry: ExplorerEntry, model: AppModel, session: UUID, ticket: UUID, urgent: Bool, _ body: @escaping @MainActor @Sendable (OpenFile) async -> T?) async -> T? {
        try? await vlcGate.run(ticket: ticket, bytes: 1, urgent: urgent) { @MainActor in
            guard !Task.isCancelled, session == model.presentationID, let file = try? await model.open(entry) else { return nil }
            defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
            return await body(file)
        }
    }
    private static func vlcFrames(_ file: OpenFile, at times: [Double], crop: ThumbnailCrop?, side: Int) async -> [CGImage] {
        // Wide enough for the square to have all its pixels.
        let aspect = crop == nil ? await file.mpegInfo(timing: false)?.aspect : nil
        let framing = crop ?? aspect.map { ThumbnailCrop.centered(aspect: $0) }
        let width = min(3840, Double(side) / max(0.05, min(1, framing?.width ?? 0.4)))
        var frames: [CGImage] = []
        for time in times {
            guard !Task.isCancelled else { return [] }
            guard let picture = await VideoStill.image(of: file, asset: nil, at: time, maxSide: width),
                  let square = try? await BackgroundWork.run({ SquareRenderer.render(picture, crop: framing, side: side) }) else {
                // A frame that cannot be read repeats the one before, so a loop keeps its length.
                if let last = frames.last { frames.append(last); continue }
                return []
            }
            frames.append(square)
        }
        return frames
    }

    static func quickLookRequest(for url: URL, pixels: Int) -> QLThumbnailGenerator.Request {
        let side = max(1, min(ThumbnailPlan.buckets.last ?? 1024, pixels))
        return QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
    }

    private static func renderStill(_ file: OpenFile, bucket: Int) async -> Poster? {
        let entry = file.entry
        switch entry.kind {
        case .image:
            return try? await BackgroundWork.run { Poster(SquareRenderer.image(file.imageSource(), side: bucket, crop: entry.thumbnail?.crop)) }
        case .video:
            guard let source = VideoSource(file) else { return nil }
            let choice = entry.thumbnail
            let duration = await source.duration()
            let time = choice.map { ThumbnailPlan.stillTime($0.start, duration: duration) } ?? ThumbnailPlan.defaultStillTime(duration: duration)
            return Poster(await source.frames(at: [time], crop: choice?.crop, side: bucket, exact: choice != nil).first, duration)
        case .pdf:
            return try? await BackgroundWork.run { Poster(DocumentRendering.firstPage(file, side: bucket)) }
        default:
            let drawn: @Sendable () throws -> Poster? = { Poster(try OfficePicture.firstPage(file, side: bucket)) }
            guard let url = file.url else { return try? await BackgroundWork.run(drawn) }
            // The bucket is already in physical pixels. Applying a second Retina
            // scale generated up to four times the needed native bitmap area.
            let request = quickLookRequest(for: url, pixels: bucket)
            let picture = try? await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
            } onCancel: { QLThumbnailGenerator.shared.cancel(request) }
            guard !Task.isCancelled else { return nil }
            guard let picture else { return OfficePicture.supports(entry.ext) ? try? await BackgroundWork.run(drawn) : nil }
            return try? await BackgroundWork.run { Poster(SquareRenderer.top(picture, side: bucket)) }
        }
    }

    private static func renderFrames(_ file: OpenFile, choice: ThumbnailChoice, bucket: Int) async -> Loop? {
        guard let source = VideoSource(file) else { return nil }
        let duration = await source.duration()
        let times = LiveFramePlan.times(start: choice.start, end: choice.end, count: choice.frames, duration: duration)
        let frames = await source.frames(at: times, crop: choice.crop, side: bucket, exact: true)
        return frames.count == times.count ? Loop(pictures: frames, duration: duration) : nil
    }
}
