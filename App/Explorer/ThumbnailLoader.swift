import SwiftUI
import AVFoundation
import ImageIO
import PDFKit
import QuickLookThumbnailing
import FileManagerCore

/// Work shared by everyone who asks for the same key: the work starts once and is cancelled
/// when its last requester leaves (a cell scrolled away, a prefetch cancelled).
@MainActor final class SharedJobs<Value: Sendable> {
    private final class Job {
        var task: Task<Value?, Never>?
        var requesters: Set<UUID> = []
    }
    private var jobs: [String: Job] = [:]

    /// Joins (or starts) the job for `key` and waits for it.
    func value(_ key: String, work: @escaping @MainActor () async -> Value?) async -> Value? {
        let requester = UUID()
        guard let task = attach(key, requester: requester, work: work) else { return nil }
        let value = await withTaskCancellationHandler { await task.value } onCancel: {
            Task { @MainActor in self.detach(key, requester: requester) }
        }
        detach(key, requester: requester)
        return Task.isCancelled ? nil : value
    }
    /// Starts (or joins) the job without waiting. Pass the returned requester to `detach`.
    func start(_ key: String, work: @escaping @MainActor () async -> Value?) -> UUID? {
        let requester = UUID()
        return attach(key, requester: requester, work: work) == nil ? nil : requester
    }
    func detach(_ key: String, requester: UUID) {
        guard let job = jobs[key], job.requesters.remove(requester) != nil, job.requesters.isEmpty else { return }
        job.task?.cancel()
        jobs[key] = nil
    }
    func cancelAll() {
        for job in jobs.values { job.task?.cancel() }
        jobs.removeAll()
    }
    private func attach(_ key: String, requester: UUID, work: @escaping @MainActor () async -> Value?) -> Task<Value?, Never>? {
        if let job = jobs[key] { job.requesters.insert(requester); return job.task }
        let job = Job()
        job.requesters.insert(requester)
        jobs[key] = job
        job.task = Task { @MainActor in
            defer { if self.jobs[key] === job { self.jobs[key] = nil } }
            return await work()
        }
        return job.task
    }
}

/// The frames of an animated tile and how long each one shows.
final class FrameSet: NSObject, @unchecked Sendable {
    let frames: [UIImage]
    let interval: Double
    init(frames: [UIImage], interval: Double) { self.frames = frames; self.interval = interval }
    var cost: Int { frames.reduce(0) { $0 + ($1.cgImage.map { $0.bytesPerRow * $0.height } ?? 0) } }
}

/// Poster images and animated-tile frames, in memory only.
///
/// Jobs are shared (a visible cell, the prefetcher and a context-menu preview asking for the
/// same image share one job) and cancelled when nobody waits any more, so fast scrolling leaves
/// no work behind. Every job queues on `ThumbnailGate` before reading bytes. Private images are
/// keyed by the session (`presentationID`): a lock makes them unreachable even before `purge`.
///
/// Animated tiles are cheap on purpose: a video is never played in a tile. A few frames (8 by
/// default) are decoded once at 360 pixels, near keyframes when spread across the video, and
/// flipped in place a couple of times a second.
@MainActor final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let posters = NSCache<NSString, UIImage>()
    private let flipbooks = NSCache<NSString, FrameSet>()
    private let posterJobs = SharedJobs<UIImage>()
    private let frameJobs = SharedJobs<FrameSet>()

    private init() {
        posters.totalCostLimit = DeviceBudget.thumbnailBytes
        posters.countLimit = 3_000
        flipbooks.totalCostLimit = DeviceBudget.thumbnailBytes / 2
    }

    static func supports(_ entry: ExplorerEntry) -> Bool {
        switch entry.kind {
        case .image, .video: return true
        // Office and other documents use Quick Look in the public library; the private library
        // renders PDFs itself. Text and web pages keep their icon: their Quick Look posters are
        // mostly blank at tile size.
        case .pdf: return true
        case .document: return entry.vaultID == nil
        case .folder, .audio, .archive, .text, .html: return false
        }
    }
    static func animates(_ entry: ExplorerEntry) -> Bool { entry.kind == .video || (entry.kind == .image && entry.ext == "gif") }
    static func key(_ entry: ExplorerEntry, session: UUID) -> String {
        let space = entry.vaultID == nil ? (entry.trashedID == nil ? "public" : "trash") : "private." + session.uuidString
        return space + "|" + entry.id + "|\(entry.modified.timeIntervalSinceReferenceDate)|\(entry.thumbnailTime)"
    }
    func cached(_ key: String) -> UIImage? { posters.object(forKey: key as NSString) }
    func cachedFrames(_ key: String) -> FrameSet? { flipbooks.object(forKey: key as NSString) }

    // MARK: Posters

    func image(for entry: ExplorerEntry, model: AppModel) async -> UIImage? {
        let key = Self.key(entry, session: model.presentationID)
        if let image = cached(key) { return image }
        guard Self.supports(entry) else { return nil }
        return await posterJobs.value(key) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return await self.makePoster(entry, key: key, model: model)
        }
    }
    /// Starts poster work for items about to scroll into view.
    func prefetch(_ entries: [ExplorerEntry], model: AppModel) -> [(key: String, requester: UUID)] {
        var tokens: [(key: String, requester: UUID)] = []
        for entry in entries where Self.supports(entry) {
            let key = Self.key(entry, session: model.presentationID)
            guard cached(key) == nil else { continue }
            let requester = posterJobs.start(key) { [weak self, weak model] in
                guard let self, let model else { return nil }
                return await self.makePoster(entry, key: key, model: model)
            }
            if let requester { tokens.append((key, requester)) }
        }
        return tokens
    }
    func detach(_ key: String, requester: UUID) { posterJobs.detach(key, requester: requester) }

    // MARK: Animated frames

    static func framesKey(_ entry: ExplorerEntry, session: UUID, count: Int, seconds: Double) -> String {
        key(entry, session: session) + "|frames|\(count)|\(seconds)"
    }
    func frames(for entry: ExplorerEntry, count: Int, seconds: Double, model: AppModel) async -> FrameSet? {
        guard Self.animates(entry) else { return nil }
        let key = Self.framesKey(entry, session: model.presentationID, count: count, seconds: seconds)
        if let set = cachedFrames(key) { return set }
        return await frameJobs.value(key) { [weak self, weak model] in
            guard let self, let model else { return nil }
            let session = model.presentationID
            guard let set = await Self.makeFrames(entry, count: count, seconds: seconds, model: model),
                  !Task.isCancelled, session == model.presentationID else { return nil }
            self.flipbooks.setObject(set, forKey: key as NSString, cost: set.cost)
            return set
        }
    }

    /// Memory warning, lock or "Clear thumbnail memory": drop every image and stop every job.
    func purge() {
        posterJobs.cancelAll(); frameJobs.cancelAll()
        posters.removeAllObjects(); flipbooks.removeAllObjects()
    }

    // MARK: Making

    private func makePoster(_ entry: ExplorerEntry, key: String, model: AppModel) async -> UIImage? {
        let session = model.presentationID
        guard let image = await Self.makePoster(entry, model: model), !Task.isCancelled, session == model.presentationID else { return nil }
        posters.setObject(image, forKey: key as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        return image
    }

    /// Opens the file for the duration of `body`, inside the thumbnail gate.
    private static func withFile<T>(_ entry: ExplorerEntry, model: AppModel, _ body: (OpenFile) async -> T?) async -> T? {
        do { try await ThumbnailGate.shared.acquire() } catch { return nil }
        defer { Task { await ThumbnailGate.shared.release() } }
        guard !Task.isCancelled, let file = try? await model.open(entry) else { return nil }
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } } }
        guard !Task.isCancelled else { return nil }
        return await body(file)
    }
    private static func asset(_ file: OpenFile) -> (AVURLAsset, EncryptedAssetLoader?)? {
        if let url = file.url { return (AVURLAsset(url: url), nil) }
        if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: file.entry.name); return (loader.asset, loader) }
        return nil
    }

    private static func makePoster(_ entry: ExplorerEntry, model: AppModel) async -> UIImage? {
        await withFile(entry, model: model) { file -> UIImage? in
            switch entry.kind {
            case .image:
                if let url = file.url { return await ThumbnailWorker.shared.image(url: url) }
                guard let data = try? await BackgroundWork.run({ try file.data(limit: DeviceBudget.imageBytes) }), !Task.isCancelled else { return nil }
                return await ThumbnailWorker.shared.image(data: data)
            case .video:
                guard let (asset, loader) = asset(file) else { return nil }
                let duration = try? await asset.load(.duration).seconds
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 640, height: 640)
                let second = PreviewPlan.posterTime(duration: duration, chosen: entry.thumbnailTime)
                let frame = try? await generator.image(at: CMTime(seconds: second, preferredTimescale: 600)).image
                withExtendedLifetime(loader) {}
                return frame.map { UIImage(cgImage: $0) }
            case .pdf where file.url == nil:
                guard let data = try? await BackgroundWork.run({ try file.data(limit: 64 * 1_048_576) }), !Task.isCancelled else { return nil }
                return await BackgroundWork.pdfPoster(data)
            default:
                guard let url = file.url else { return nil }
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 320, height: 320), scale: 2, representationTypes: .thumbnail)
                return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
            }
        }
    }

    private static func makeFrames(_ entry: ExplorerEntry, count: Int, seconds: Double, model: AppModel) async -> FrameSet? {
        await withFile(entry, model: model) { file -> FrameSet? in
            if entry.kind == .image {
                guard let data = try? await BackgroundWork.run({ try file.data(limit: 16 * 1_048_576) }), !Task.isCancelled else { return nil }
                return await ThumbnailWorker.shared.gifFrames(data: data, limit: max(count, 12))
            }
            guard let (asset, loader) = asset(file) else { return nil }
            let duration = (try? await asset.load(.duration).seconds) ?? .nan
            // The length is known now: tiles and sorting by length need not read it again.
            if duration.isFinite, duration > 0 { DurationStore.shared.record(duration, for: entry, session: model.presentationID) }
            let chosen = entry.thumbnailTime.isFinite && entry.thumbnailTime > 0
            let times = PreviewPlan.times(duration: duration, start: entry.thumbnailTime, segment: seconds, count: count)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 360, height: 360)
            // Spread frames snap to nearby keyframes (cheap to decode); a chosen segment is exact.
            let tolerance = CMTime(seconds: chosen ? 0.1 : 2, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            var frames: [UIImage] = []
            for await result in generator.images(for: times.map { CMTime(seconds: $0, preferredTimescale: 600) }) {
                if Task.isCancelled { generator.cancelAllCGImageGeneration(); return nil }
                if let image = (try? result.image) { frames.append(UIImage(cgImage: image)) }
            }
            withExtendedLifetime(loader) {}
            guard frames.count > 1 else { return nil }
            let interval = chosen ? min(0.6, max(0.15, min(seconds, duration.isFinite ? duration : seconds) / Double(frames.count))) : 0.55
            return FrameSet(frames: frames, interval: interval)
        }
    }
}

extension ThumbnailWorker {
    /// Up to `limit` evenly chosen frames of an animated image at 360 pixels, with the interval
    /// that keeps the original running time.
    func gifFrames(data: Data, limit: Int) -> FrameSet? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let total = CGImageSourceGetCount(source)
        guard total > 1 else { return nil }
        let picked = min(total, max(2, limit))
        var duration = 0.0
        for index in 0..<total {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += max(0.02, delay)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 360,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        var frames: [UIImage] = []
        for step in 0..<picked {
            let index = step * total / picked
            if let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) { frames.append(UIImage(cgImage: image)) }
        }
        guard frames.count > 1 else { return nil }
        return FrameSet(frames: frames, interval: min(0.5, max(0.05, duration / Double(frames.count))))
    }
}

extension BackgroundWork {
    /// First page of a PDF held in memory, rendered off the main actor.
    static func pdfPoster(_ data: Data) async -> UIImage? {
        try? await run {
            guard let page = PDFDocument(data: data)?.page(at: 0) else { return nil }
            return page.thumbnail(of: CGSize(width: 480, height: 480), for: .cropBox)
        }
    }
}
