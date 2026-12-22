import SwiftUI
import AVFoundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers
import FileManagerCore

struct ThumbnailOwner: Hashable, Sendable {
    let space: String; let item: String; let variant: String
    struct Item: Hashable { let space: String; let item: String }
    var identity: Item { Item(space: space, item: item) }
}

/// Work shared by everyone who asks for the same key: the work starts once and is cancelled
/// when its last requester leaves (a cell scrolled away, a prefetch cancelled). Work started for
/// a prefetch is promoted when a cell on screen starts waiting for it.
@MainActor final class SharedJobs<Value: Sendable> {
    private final class Job {
        var task: Task<Value?, Never>?
        var requesters: Set<UUID> = []
        let owner: ThumbnailOwner?
        var urgent: Bool
        var promote: (@MainActor () -> Void)?
        init(owner: ThumbnailOwner?, urgent: Bool, promote: (@MainActor () -> Void)?) { self.owner = owner; self.urgent = urgent; self.promote = promote }
    }
    private var jobs: [String: Job] = [:]

    /// Joins (or starts) the job for `key` and waits for it.
    func value(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = true, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let requester = UUID()
        guard let task = attach(key, requester: requester, owner: owner, urgent: urgent, promote: promote, work: work) else { return nil }
        let value = await withTaskCancellationHandler { await task.value } onCancel: {
            Task { @MainActor in self.detach(key, requester: requester) }
        }
        detach(key, requester: requester)
        return Task.isCancelled ? nil : value
    }
    /// Starts (or joins) the job without waiting. Pass the returned requester to `detach`.
    func start(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = false, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Value?) -> UUID? {
        let requester = UUID()
        return attach(key, requester: requester, owner: owner, urgent: urgent, promote: promote, work: work) == nil ? nil : requester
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
    func cancel(where matches: (ThumbnailOwner) -> Bool) {
        for (key, job) in jobs where job.owner.map(matches) == true {
            jobs.removeValue(forKey: key); job.task?.cancel()
        }
    }
    private func attach(_ key: String, requester: UUID, owner: ThumbnailOwner?, urgent: Bool, promote: (@MainActor () -> Void)?, work: @escaping @MainActor () async -> Value?) -> Task<Value?, Never>? {
        if let job = jobs[key] {
            job.requesters.insert(requester)
            if urgent, !job.urgent { job.urgent = true; job.promote?() }
            return job.task
        }
        let job = Job(owner: owner, urgent: urgent, promote: promote)
        job.requesters.insert(requester)
        jobs[key] = job
        job.task = Task { @MainActor in
            defer { if self.jobs[key] === job { self.jobs[key] = nil } }
            guard !Task.isCancelled else { return nil }
            let result = await work()
            return Task.isCancelled ? nil : result
        }
        return job.task
    }
}

/// The frames of a live tile, small and decoded, and how long each one shows.
final class FrameSet: NSObject, @unchecked Sendable {
    let frames: [CGImage]
    let interval: Double
    init(frames: [CGImage], interval: Double) { self.frames = frames; self.interval = interval }
    var cost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

/// A poster satisfies a still request, but is only a placeholder for a live
/// request. Conversely, a still picker need not retain an entire flipbook.
struct ThumbnailSeed {
    let image: UIImage?
    let frames: FrameSet?
    let complete: Bool
    static let empty = Self(image: nil, frames: nil, complete: false)

    static func resolve(live: Bool, still: @autoclosure () -> UIImage?, loop: @autoclosure () -> FrameSet?,
                        placeholder: @autoclosure () -> UIImage?) -> Self {
        if live {
            if let set = loop() { return .init(image: nil, frames: set, complete: true) }
            return .init(image: still() ?? placeholder(), frames: nil, complete: false)
        }
        if let image = still() { return .init(image: image, frames: nil, complete: true) }
        if let first = loop()?.frames.first { return .init(image: UIImage(cgImage: first), frames: nil, complete: true) }
        return .init(image: placeholder(), frames: nil, complete: false)
    }
}

/// A RAM cache purge alone does not free frames retained by mounted SwiftUI
/// cells. Freeze those cells to their current poster, then restore only demand
/// from still-visible views after a quiet interval.
@MainActor final class ThumbnailPressure: ObservableObject {
    static let shared = ThumbnailPressure()
    @Published private(set) var constrained = false
    private var cooldown: Task<Void, Never>?
    func received() {
        cooldown?.cancel()
        if !constrained { constrained = true }
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.constrained = false
        }
    }
}

/// Square thumbnails: in memory (sized by cost), on disk as small HEIC files at the cell's pixel
/// size (sealed for the private library, see `ThumbnailStore`), and made from the file only when
/// neither has them.
///
/// A cell shows a memory hit in the same frame it is configured, else a tiny copy of the last
/// picture it had, while the disk or the file is read off the main actor. Jobs are shared (the
/// visible cell, the prefetcher and a context-menu preview share one) and cancelled when nobody
/// waits any more, so fast scrolling leaves no work behind; making from the file queues on
/// `ThumbnailGate`, cells on screen first. Private images in memory are keyed by the session
/// (`presentationID`): a lock makes them unreachable even before `purge`.
///
/// Videos may have a chosen thumbnail (`ThumbnailChoice`): a still frame or a live loop of a few
/// frames, each with its own square crop. Live frames are rendered once, small, and kept like
/// stills; the tile flips them on one shared clock (`FlipbookClock`).
@MainActor final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    let store: ThumbnailStore
    private let images = NSCache<NSString, UIImage>()
    /// Tiny copies (48 px) of recent pictures, kept longer than the pictures: what a cell shows
    /// while its picture is read again.
    private let placeholders = NSCache<NSString, UIImage>()
    private let flipbooks = NSCache<NSString, FrameSet>()
    private let imageJobs = SharedJobs<UIImage>()
    private let frameJobs = SharedJobs<FrameSet>()
    private let pinnedJobs = SharedJobs<Void>()
    private let dockReads = SharedJobs<UIImage>()
    private let pinnedGate = ThumbnailAdmission(bytes: 2, jobs: 2)
    private var sealer: (session: UUID, value: ThumbnailSealer)?
    /// Disk encoding is useful only as a bounded background job. During a fast
    /// scroll, never queue thousands of decoded images or private sealing keys.
    private struct CacheWrite { let id: UUID; let owner: ThumbnailOwner; let task: Task<Void, Never> }
    private var diskJobs: [String: CacheWrite] = [:]
    private let decodeGate = ThumbnailAdmission(bytes: (DeviceBudget.highMemory ? 96 : 40) * 1_048_576, jobs: DeviceBudget.thumbnailJobs)
    private func promote(_ ticket: UUID) {
        let gate = decodeGate
        Task { await gate.promote(ticket); await ThumbnailGate.shared.promote(ticket) }
    }
    private func cacheLater(_ key: ThumbnailSlot, space: ThumbnailSpace, frames: [CGImage], duration: Double?, memoryKey: String, owner: ThumbnailOwner) {
        guard diskJobs[memoryKey] == nil, diskJobs.count < DeviceBudget.thumbnailJobs else { return }
        let store = store
        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            defer { if self?.diskJobs[memoryKey]?.id == id { self?.diskJobs[memoryKey] = nil } }
            _ = try? await BackgroundWork.run(priority: .utility) {
                try Task.checkCancellation()
                var encoded: [Data] = []
                for frame in frames {
                    try Task.checkCancellation()
                    guard let bytes = ThumbnailCodec.encode(frame) else { return }
                    encoded.append(bytes)
                }
                try Task.checkCancellation()
                store.write(ThumbnailPacket(frames: encoded, duration: duration).parts, key: key, in: space)
            }
        }
        diskJobs[memoryKey] = CacheWrite(id: id, owner: owner, task: task)
    }
    private func cancelDiskJobs(where matches: (ThumbnailOwner) -> Bool = { _ in true }) {
        for (key, job) in diskJobs where matches(job.owner) {
            diskJobs.removeValue(forKey: key); job.task.cancel()
        }
    }


    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        store = ThumbnailStore(root: caches.appendingPathComponent("Thumbnails", isDirectory: true))
        images.totalCostLimit = DeviceBudget.thumbnailBytes
        placeholders.totalCostLimit = DeviceBudget.thumbnailBytes / 8
        placeholders.countLimit = 20_000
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
    /// A video whose chosen thumbnail is a live loop.
    static func live(_ entry: ExplorerEntry) -> Bool { entry.kind == .video && entry.thumbnail?.mode == .live }
    /// The item in memory: library, item and version. Lengths share it (`DurationStore`).
    static func key(_ entry: ExplorerEntry, session: UUID) -> String {
        sourceIdentity(entry, session: session) + "|\(entry.modified.timeIntervalSinceReferenceDate)|\(entry.size)"
    }
    /// The actual source, not an album's reusable artwork slot. A new file
    /// at an old path must not inherit its previous image or duration.
    static func sourceIdentity(_ entry: ExplorerEntry, session: UUID) -> String {
        let identity = entry.storage?.uuidString ?? entry.publicIdentity.map {
            "\($0.device):\($0.inode):\($0.created.timeIntervalSinceReferenceDate)"
        } ?? (entry.publicPath ?? entry.id)
        return space(entry, session: session) + "|" + identity
    }
    private static func space(_ entry: ExplorerEntry, session: UUID) -> String {
        entry.vaultID == nil ? (entry.trashedID == nil ? "public" : "trash") : "private." + session.uuidString
    }
    /// A public copy inherits its source's thumbnail xattr but not its file identity.
    /// A rename retains the slot, while independent copies never evict each other.
    static func item(_ entry: ExplorerEntry) -> String {
        if let identity = entry.thumbnailIdentity { return identity }
        if let id = entry.vaultID { return id.uuidString }
        if let id = entry.publicIdentity {
            return "file:\(id.device):\(id.inode):\(id.created.timeIntervalSinceReferenceDate)"
        }
        return "path:" + (entry.publicPath ?? entry.id)
    }
    /// Everything that changes the picture: the file's content, the choice and the renderer.
    /// Private content is named by its storage ID (a rename or move keeps it); public files by
    /// their modification date and size.
    static func variant(_ entry: ExplorerEntry) -> String {
        let publicVersion = entry.publicIdentity.map { "\($0.device):\($0.inode):\($0.created.timeIntervalSinceReferenceDate)" }
            ?? (entry.thumbnailIdentity == nil ? "" : (entry.publicPath ?? entry.id))
        let content = entry.storage.map { $0.uuidString } ?? "\(entry.modified.timeIntervalSinceReferenceDate)|" + publicVersion
        return "r1|" + content + "|\(entry.size)|" + (entry.kind == .video ? entry.thumbnail?.variant ?? "auto" : (entry.kind == .image ? entry.thumbnail?.variant ?? "file" : "file"))
    }
    private static func owner(_ entry: ExplorerEntry, _ session: UUID) -> ThumbnailOwner {
        ThumbnailOwner(space: space(entry, session: session), item: item(entry), variant: variant(entry))
    }
    private static func slot(live: Bool, bucket: Int) -> String { (live ? "l" : "s") + String(bucket) }
    private static func memoryKey(_ entry: ExplorerEntry, session: UUID, slot: String) -> String {
        space(entry, session: session) + "|" + item(entry) + "|" + slot + "|" + variant(entry)
    }
    private static func placeholderKey(_ entry: ExplorerEntry, session: UUID) -> String {
        space(entry, session: session) + "|" + item(entry) + "|" + variant(entry)
    }

    // MARK: Asking

    func cached(_ entry: ExplorerEntry, bucket: Int, session: UUID) -> UIImage? {
        images.object(forKey: Self.memoryKey(entry, session: session, slot: Self.slot(live: false, bucket: bucket)) as NSString)
    }
    func placeholder(_ entry: ExplorerEntry, session: UUID) -> UIImage? { placeholders.object(forKey: Self.placeholderKey(entry, session: session) as NSString) }
    func cachedFrames(_ entry: ExplorerEntry, bucket: Int, session: UUID) -> FrameSet? {
        flipbooks.object(forKey: Self.memoryKey(entry, session: session, slot: Self.slot(live: true, bucket: ThumbnailPlan.liveBucket(pixels: Double(bucket), frames: entry.thumbnail?.frames ?? 1))) as NSString)
    }
    func seed(_ entry: ExplorerEntry, bucket: Int, session: UUID, allowLive: Bool) -> ThumbnailSeed {
        guard Self.supports(entry) else { return .empty }
        let hasLive = Self.live(entry)
        return ThumbnailSeed.resolve(live: allowLive && hasLive, still: cached(entry, bucket: bucket, session: session),
            loop: hasLive ? cachedFrames(entry, bucket: bucket, session: session) : nil, placeholder: placeholder(entry, session: session))
    }

    /// The square still of `entry` at `bucket` pixels. Cells on screen are urgent; prefetches not.
    func image(for entry: ExplorerEntry, bucket: Int, model: AppModel, urgent: Bool = true) async -> UIImage? {
        let session = model.presentationID
        let slot = Self.slot(live: false, bucket: bucket), key = Self.memoryKey(entry, session: session, slot: slot)
        if let image = images.object(forKey: key as NSString) { return image }
        guard Self.supports(entry) else { return nil }
        let ticket = UUID()
        return await imageJobs.value(key, owner: Self.owner(entry, session), urgent: urgent, promote: { self.promote(ticket) }) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return await self.makeImage(entry, bucket: bucket, slot: slot, key: key, model: model, session: session, ticket: ticket, urgent: urgent)
        }
    }
    /// Saved dock icons are always exactly 128 pixels. Restoring an overlay can read
    /// these tiny packets, but must never open source files, start players or rewrite a cache.
    static let dockSide = 128

    func savedDockPoster(for entry: ExplorerEntry, model: AppModel) async -> UIImage? {
        let session = model.presentationID, side = Self.dockSide
        guard !Task.isCancelled, !ThumbnailPressure.shared.constrained, Self.supports(entry),
              entry.vaultID == nil || model.inVault else { return nil }
        if let image = cached(entry, bucket: side, session: session) { return image }
        let slot = Self.slot(live: false, bucket: side), store = store
        let key = Self.memoryKey(entry, session: session, slot: slot)
        let disk = ThumbnailSlot(item: Self.item(entry), slot: slot, variant: Self.variant(entry))
        return await dockReads.value(key, owner: Self.owner(entry, session)) { [weak self, weak model] in
            guard let self, let model, session == model.presentationID,
                  let space = await self.space(private: entry.vaultID != nil, model: model),
                  !Task.isCancelled, session == model.presentationID else { return nil }
            let hit: Poster? = try? await self.decodeGate.run(ticket: UUID(), bytes: ThumbnailAdmission.pixelBytes(side: side, frames: 1), urgent: true) {
                try await BackgroundWork.run(priority: .userInitiated) {
                    try Task.checkCancellation()
                    guard let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: side, frames: 1)),
                          let packet = ThumbnailPacket(parts: parts, expectedFrames: 1) else { return nil as Poster? }
                    return Poster(ThumbnailCodec.decode(packet.frames[0], side: side), packet.duration)
                }
            }
            guard let hit, !Task.isCancelled, session == model.presentationID, !ThumbnailPressure.shared.constrained else { return nil }
            let image = UIImage(cgImage: hit.picture)
            self.images.setObject(image, forKey: key as NSString, cost: hit.picture.bytesPerRow * hit.picture.height)
            if let seconds = hit.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
            return image
        }
    }

    /// A saved group explicitly requested a persisted dock icon. Ordinary speculative writes
    /// may be declined under load, and a RAM hit says nothing about the disk. Admit at most
    /// two explicit saves, coalesce identical requests and never rewrite a valid cache hit.
    func persistPoster(for entry: ExplorerEntry, bucket: Int, model: AppModel, copyingFrom donor: ExplorerEntry? = nil) async {
        let session = model.presentationID, slot = Self.slot(live: false, bucket: bucket)
        let key = Self.memoryKey(entry, session: session, slot: slot)
        let owner = Self.owner(entry, session), gate = pinnedGate
        _ = await pinnedJobs.value(key, owner: owner, urgent: false) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return try? await gate.run(ticket: UUID(), bytes: 1, urgent: false) {
                await self.persistOne(entry, bucket: bucket, slot: slot, key: key, model: model, session: session, donor: donor)
            }
        }
    }
    private func persistOne(_ entry: ExplorerEntry, bucket: Int, slot: String, key: String, model: AppModel, session: UUID, donor: ExplorerEntry?) async {
        guard !Task.isCancelled, session == model.presentationID,
              let space = await space(private: entry.vaultID != nil, model: model),
              !Task.isCancelled, session == model.presentationID else { return }
        let disk = ThumbnailSlot(item: Self.item(entry), slot: slot, variant: Self.variant(entry)), store = store
        // A duplicate may reuse its parent's verified encoded packet, not its original movie.
        // The caller supplies a donor only when source, selected instant and presentation match.
        let prior = donor.map { ThumbnailSlot(item: Self.item($0), slot: slot, variant: Self.variant($0)) }
        let handled: Bool = (try? await BackgroundWork.run(priority: .utility) {
            try Task.checkCancellation()
            func valid(_ key: ThumbnailSlot) -> [Data]? {
                guard let parts = store.read(key, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: 1)),
                      let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
                      ThumbnailCodec.decode(packet.frames[0], side: bucket) != nil else { return nil }
                return parts
            }
            if valid(disk) != nil { return true }
            guard let prior, prior != disk, let verified = valid(prior) else { return false }
            try Task.checkCancellation()
            // Low disk space/eviction never invalidates saved metadata or justifies
            // reopening the original and retrying the same cache write.
            store.write(verified, key: disk, in: space)
            return true
        }) ?? false
        guard !handled, !Task.isCancelled, session == model.presentationID else { return }
        let picture: CGImage
        if let donor, let inMemory = cached(donor, bucket: bucket, session: session)?.cgImage { picture = inMemory }
        else if let decoded = await image(for: entry, bucket: bucket, model: model, urgent: false)?.cgImage { picture = decoded }
        else { return }
        if let pending = diskJobs[key] { await pending.task.value }
        guard !Task.isCancelled, session == model.presentationID else { return }
        let seconds = DurationStore.shared.cached(entry, session: session)
        _ = try? await BackgroundWork.run(priority: .utility) {
            try Task.checkCancellation()
            if let parts = store.read(disk, in: space, byteLimit: ThumbnailAdmission.encodedLimit(side: bucket, frames: 1)),
               let packet = ThumbnailPacket(parts: parts, expectedFrames: 1),
               ThumbnailCodec.decode(packet.frames[0], side: bucket) != nil { return }
            guard let data = ThumbnailCodec.encode(picture) else { return }
            try Task.checkCancellation()
            store.write(ThumbnailPacket(frames: [data], duration: seconds).parts, key: disk, in: space)
        }
    }

    /// The live frames of `entry` (nil when it has none or they cannot be made).
    func frames(for entry: ExplorerEntry, bucket: Int, model: AppModel, urgent: Bool = true) async -> FrameSet? {
        guard Self.live(entry), !ThumbnailPressure.shared.constrained else { return nil }
        let session = model.presentationID, bucket = ThumbnailPlan.liveBucket(pixels: Double(bucket), frames: entry.thumbnail?.frames ?? 1)
        let slot = Self.slot(live: true, bucket: bucket), key = Self.memoryKey(entry, session: session, slot: slot)
        if let set = flipbooks.object(forKey: key as NSString) { return set }
        let ticket = UUID()
        return await frameJobs.value(key, owner: Self.owner(entry, session), urgent: urgent, promote: { self.promote(ticket) }) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return await self.makeFrames(entry, bucket: bucket, slot: slot, key: key, model: model, session: session, ticket: ticket, urgent: urgent)
        }
    }

    struct Token { let key: String; let requester: UUID }
    /// Starts work for items about to scroll into view (`pixels`: their side).
    func prefetch(_ entry: ExplorerEntry, bucket: Int, model: AppModel) -> Token? {
        guard !ThumbnailPressure.shared.constrained, Self.supports(entry) else { return nil }
        let session = model.presentationID, ticket = UUID()
        let promote: @MainActor () -> Void = { self.promote(ticket) }
        // UIKit prefetch is speculative. Never decode a whole flipbook for a tile that
        // might never appear. Its visible tile promotes the shared still request and
        // displays that result before asking for the more expensive animation.
        if Self.live(entry), cachedFrames(entry, bucket: bucket, session: session) != nil { return nil }
        let slot = Self.slot(live: false, bucket: bucket), key = Self.memoryKey(entry, session: session, slot: slot)
        guard images.object(forKey: key as NSString) == nil else { return nil }
        let requester = imageJobs.start(key, owner: Self.owner(entry, session), promote: promote) { [weak self, weak model] in
            guard let self, let model else { return nil }
            return await self.makeImage(entry, bucket: bucket, slot: slot, key: key, model: model, session: session, ticket: ticket, urgent: false)
        }
        return requester.map { Token(key: key, requester: $0) }
    }
    func detach(_ token: Token) {
        imageJobs.detach(token.key, requester: token.requester)
    }

    // MARK: Forgetting

    /// Memory warning or lock: drop every image in memory, stop every job and forget the
    /// private library's sealing key. The disk keeps its (sealed) files.
    func memoryWarning() { ThumbnailPressure.shared.received(); purge() }
    func purge() {
        imageJobs.cancelAll(); frameJobs.cancelAll(); pinnedJobs.cancelAll(); dockReads.cancelAll()
        images.removeAllObjects(); placeholders.removeAllObjects(); flipbooks.removeAllObjects()
        cancelDiskJobs(); sealer = nil
    }
    /// A slot is stable across presentation edits; its variant header makes
    /// old results unreadable and a later cache publication replaces it. Do NOT
    /// race the newly selected choice by deleting its entire directory.
    func choiceChanged(_ entry: ExplorerEntry, session: UUID) {
        let owner = Self.owner(entry, session)
        cancelDiskJobs { $0 == owner }; imageJobs.cancel { $0 == owner }; frameJobs.cancel { $0 == owner }; pinnedJobs.cancel { $0 == owner }; dockReads.cancel { $0 == owner }
    }
    /// A permanent deletion retires all variants of only those items.
    func forget(_ entries: [ExplorerEntry], model: AppModel) async {
        let wanted = entries.filter { Self.supports($0) }
        guard !wanted.isEmpty else { return }
        let session = model.presentationID
        let owners = Set(wanted.map { Self.owner($0, session).identity })
        let matches: (ThumbnailOwner) -> Bool = { owners.contains($0.identity) }
        cancelDiskJobs(where: matches); imageJobs.cancel(where: matches); frameJobs.cancel(where: matches); pinnedJobs.cancel(where: matches); dockReads.cancel(where: matches)
        let sealed = wanted.contains { $0.vaultID != nil } ? await space(private: true, model: model) : nil
        let store = store
        let work = wanted.compactMap { entry -> (String, ThumbnailSpace)? in
            if entry.vaultID != nil { return sealed.map { (Self.item(entry), $0) } }
            return (Self.item(entry), .shared)
        }
        _ = try? await BackgroundWork.run { for (item, space) in work { store.forget(item: item, in: space) } }
    }
    /// Removes the private library's images of items it no longer has. Run after unlocking and
    /// after emptying Recently Deleted.
    func sweepPrivate(model: AppModel) async {
        let origin = model.fileInteractionSession
        guard model.inVault, let access = model.privateAlbumSession,
              let space = await space(private: true, model: model), origin == model.fileInteractionSession else { return }
        let vault = model.vault
        await store.sweep(in: space) {
            // Validate again after the cache scan, not only before starting it.
            guard await MainActor.run(body: { model.fileInteractionSession == origin && model.privateAlbumSession == access }) else { throw CancellationError() }
            let items = try await vault.thumbnailMaintenanceItems(session: access)
            guard await MainActor.run(body: { model.fileInteractionSession == origin && model.privateAlbumSession == access }) else { throw CancellationError() }
            return items
        }
    }
    /// Settings → Clear Thumbnail Cache: every rendered image of every library goes; the choices
    /// stay with the files and the images are made again when shown.
    func clearDisk() async {
        purgeImages(); cancelDiskJobs()
        let store = store
        _ = try? await BackgroundWork.run { store.clear() }
    }
    /// Memory only, keeping the sealing key.
    private func purgeImages() {
        imageJobs.cancelAll(); frameJobs.cancelAll(); pinnedJobs.cancelAll(); dockReads.cancelAll()
        images.removeAllObjects(); placeholders.removeAllObjects(); flipbooks.removeAllObjects()
    }
    func diskSize() async -> Int64 {
        let store = store
        return (try? await BackgroundWork.run { store.size() }) ?? 0
    }

    // MARK: Making

    private func space(private isPrivate: Bool, model: AppModel) async -> ThumbnailSpace? {
        guard isPrivate else { return .shared }
        guard model.inVault, let session = model.privateAlbumSession else { return nil }
        if let sealer, sealer.session == session { return .sealed(sealer.value) }
        guard let made = try? await model.vault.thumbnailSealer(session: session), model.inVault, session == model.privateAlbumSession else { return nil }
        sealer = (session, made)
        return .sealed(made)
    }

    private struct Poster: @unchecked Sendable {
        let picture: CGImage
        let duration: Double?
        init?(_ picture: CGImage?, _ duration: Double? = nil) {
            guard let picture else { return nil }
            self.picture = picture; self.duration = duration
        }
    }
    private struct Loop: @unchecked Sendable { let pictures: [CGImage]; let duration: Double? }

    private func makeImage(_ entry: ExplorerEntry, bucket: Int, slot: String, key: String, model: AppModel, session: UUID, ticket: UUID, urgent: Bool) async -> UIImage? {
        guard session == model.presentationID, let space = await space(private: entry.vaultID != nil, model: model),
              session == model.presentationID, !Task.isCancelled else { return nil }
        let disk = ThumbnailSlot(item: Self.item(entry), slot: slot, variant: Self.variant(entry)), store = store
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
        if rendered == nil, !Task.isCancelled, let made = await Self.withFile(entry, model: model, session: session, ticket: ticket, urgent: urgent, { file in await Self.renderStill(file, bucket: bucket) }) {
            rendered = made
            if !Task.isCancelled, session == model.presentationID {
                cacheLater(disk, space: space, frames: [made.picture], duration: made.duration, memoryKey: key, owner: Self.owner(entry, session))
            }
        }
        guard let rendered, !Task.isCancelled, session == model.presentationID else { return nil }
        if let seconds = rendered.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
        let picture = rendered.picture, image = UIImage(cgImage: picture)
        images.setObject(image, forKey: key as NSString, cost: picture.bytesPerRow * picture.height)
        rememberPlaceholder(picture, entry: entry, session: session)
        return image
    }

    private func makeFrames(_ entry: ExplorerEntry, bucket: Int, slot: String, key: String, model: AppModel, session: UUID, ticket: UUID, urgent: Bool) async -> FrameSet? {
        guard let choice = entry.thumbnail, choice.mode == .live else { return nil }
        guard session == model.presentationID, let space = await space(private: entry.vaultID != nil, model: model),
              session == model.presentationID, !Task.isCancelled else { return nil }
        let disk = ThumbnailSlot(item: Self.item(entry), slot: slot, variant: Self.variant(entry)), store = store
        let bytes = ThumbnailAdmission.pixelBytes(side: bucket, frames: choice.frames)
        var loop = try? await decodeGate.run(ticket: ticket, bytes: bytes, urgent: urgent) {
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
            loop = await Self.withFile(entry, model: model, session: session, ticket: ticket, urgent: urgent) { file in
                try? await gate.run(ticket: ticket, bytes: bytes, urgent: urgent) {
                    await Self.renderFrames(file, choice: choice, bucket: bucket)
                }
            }
            if let loop, !Task.isCancelled, session == model.presentationID {
                cacheLater(disk, space: space, frames: loop.pictures, duration: loop.duration, memoryKey: key, owner: Self.owner(entry, session))
            }
        }
        guard let loop, loop.pictures.count >= LiveFramePlan.minimumFrames, !Task.isCancelled, session == model.presentationID else { return nil }
        if let seconds = loop.duration { DurationStore.shared.record(seconds, for: entry, session: session) }
        let frames = loop.pictures
        let set = FrameSet(frames: frames, interval: LiveFramePlan.interval(start: choice.start, end: choice.end, count: frames.count))
        flipbooks.setObject(set, forKey: key as NSString, cost: set.cost)
        rememberPlaceholder(frames[0], entry: entry, session: session)
        return set
    }

    private func rememberPlaceholder(_ picture: CGImage, entry: ExplorerEntry, session: UUID) {
        let key = Self.placeholderKey(entry, session: session) as NSString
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
            guard let url = file.url else { return nil }
            // The bucket is already in physical pixels. Applying a second Retina
            // scale generated up to four times the needed native bitmap area.
            let request = quickLookRequest(for: url, pixels: bucket)
            let picture = try? await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
            } onCancel: { QLThumbnailGenerator.shared.cancel(request) }
            guard let picture, !Task.isCancelled else { return nil }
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

/// A video to take frames from: a plain file or a private one read through the encrypted loader.
struct VideoSource {
    let asset: AVURLAsset
    private let loader: EncryptedAssetLoader?
    init?(_ file: OpenFile) {
        if let url = file.url { asset = AVURLAsset(url: url); loader = nil }
        else if let reader = file.reader, let made = EncryptedAssetLoader(reader: reader, name: file.entry.name, sourceID: file.id) { loader = made; asset = made.asset }
        else { return nil }
    }
    func duration() async -> Double? {
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }
    /// The upright frame size.
    func size() async -> CGSize? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let loaded = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let size = CGRect(origin: .zero, size: loaded.0).applying(loaded.1).size
        return size.width > 0 && size.height > 0 ? CGSize(width: abs(size.width), height: abs(size.height)) : nil
    }
    /// Square frames at `times`, cropped and drawn at `side` pixels. `exact` decodes the very
    /// frames asked for; otherwise the nearest keyframe within a second will do. A frame that
    /// cannot be decoded repeats its neighbour, so a loop keeps its length; none when all fail.
    func frames(at times: [Double], crop: ThumbnailCrop?, side: Int, exact: Bool) async -> [CGImage] {
        let upright = await size() ?? CGSize(width: 16, height: 9)
        let aspect = upright.width / upright.height
        let crop = crop.flatMap { $0.valid ? $0 : nil } ?? ThumbnailCrop.centered(aspect: aspect)
        let longer = max(upright.width, upright.height)
        guard longer.isFinite, longer > 0, side > 0 else { return [] }
        let scale = min(1, Double(side) / max(1, crop.width * upright.width), 4096 / longer)
        return await decode(at: times, maximumSize: CGSize(width: max(1, ceil(upright.width * scale)), height: max(1, ceil(upright.height * scale))),
                            exact: exact) { SquareRenderer.render($0, crop: crop, side: side) }
    }
    /// The editor retains the *selected* moments in memory. Reframing never
    /// reads the video again or spins up a player behind the preview.
    func previewFrames(at times: [Double]) async -> [CGImage] {
        guard !times.isEmpty, times.count <= LiveFramePlan.maximumFrames else { return [] }
        // Budget 8 bytes per pixel for HDR plus stride alignment. The native
        // decoder has its own buffers; this bounds our retained preview pixels.
        let side = min(1280, floor(sqrt(Double(24 * 1_048_576) / (8 * Double(times.count)))) - 16)
        return await decode(at: times, maximumSize: CGSize(width: side, height: side), exact: true) { $0 }
    }
    private func decode(at times: [Double], maximumSize: CGSize, exact: Bool,
                        transform: (CGImage) -> CGImage?) async -> [CGImage] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        // Results carry a requested timestamp, not an ordering guarantee.
        // Deduplicate quantized times, then restore exact requested order.
        let requested = times.map { CMTime(seconds: $0, preferredTimescale: 600) }
        guard requested.allSatisfy({ $0.isNumeric && $0.value >= 0 }) else { return [] }
        let ticks = requested.map(\.value)
        let unique = Set(ticks).sorted().map { CMTime(value: $0, timescale: 600) }
        // Scrolling away or covering a slow file must cancel the native decode
        // while awaiting its first frame, not only after that frame arrives.
        let decoded = await withTaskCancellationHandler {
            var output: [Int64: CGImage] = [:]
            guard !Task.isCancelled else { return output }
            for await result in generator.images(for: unique) {
                guard !Task.isCancelled else { break }
                let tick = result.requestedTime.convertScale(600, method: .default).value
                if let frame = (try? result.image).flatMap(transform) { output[tick] = frame }
            }
            return output
        } onCancel: { generator.cancelAllCGImageGeneration() }
        withExtendedLifetime(loader) {}
        guard !Task.isCancelled else { return [] }
        let frames = ticks.map { decoded[$0] }
        guard let first = frames.first(where: { $0 != nil }) ?? nil else { return [] }
        var previous = first
        return frames.map { frame in if let frame { previous = frame }; return frame ?? previous }
    }
}

/// Low-frequency edge colors stretch into a matte without reflecting details,
/// drawing a second full frame, or sampling every pixel from Swift. Separate
/// leading/trailing profiles preserve the local color at each boundary.
struct ThumbnailEdges {
    let first: CGImage
    let last: CGImage
    let horizontalBars: Bool
    init?(_ source: CGImage) {
        horizontalBars = source.width >= source.height
        let w = source.width, h = source.height
        // Average a thin band rather than a single noisy compression row.
        let depth = max(1, min(12, min(w, h) / 48))
        let firstRect = horizontalBars ? CGRect(x: 0, y: 0, width: w, height: depth) : CGRect(x: 0, y: 0, width: depth, height: h)
        let lastRect = horizontalBars ? firstRect.offsetBy(dx: 0, dy: CGFloat(h - depth)) : firstRect.offsetBy(dx: CGFloat(w - depth), dy: 0)
        let samples = min(16, horizontalBars ? w : h)
        let sw = horizontalBars ? samples : 1, sh = horizontalBars ? 1 : samples
        guard let context = SquareRenderer.context(width: sw, height: sh) else { return nil }
        let target = CGRect(x: 0, y: 0, width: sw, height: sh)
        func profile(_ rect: CGRect) -> CGImage? {
            guard let band = source.cropping(to: rect) else { return nil }
            context.clear(target); context.interpolationQuality = .high
            context.draw(band, in: target)
            return context.makeImage()
        }
        guard let a = profile(firstRect), let b = profile(lastRect) else { return nil }
        first = a; last = b
    }
    /// Coordinates are upright/top-left, both here and in the interactive editor.
    static func bands(media: CGRect, canvas: CGRect, horizontal: Bool) -> (CGRect, CGRect) {
        if horizontal {
            return (CGRect(x: media.minX, y: canvas.minY, width: media.width, height: max(0, media.minY - canvas.minY)),
                    CGRect(x: media.minX, y: media.maxY, width: media.width, height: max(0, canvas.maxY - media.maxY)))
        }
        return (CGRect(x: canvas.minX, y: media.minY, width: max(0, media.minX - canvas.minX), height: media.height),
                CGRect(x: media.maxX, y: media.minY, width: max(0, canvas.maxX - media.maxX), height: media.height))
    }
}

/// Draws a square part of a picture at an exact pixel size, decoded and ready to display.
enum SquareRenderer {
    static func context(width: Int, height: Int) -> CGContext? {
        guard let color = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                         space: color, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }
    static func render(_ image: CGImage, crop: ThumbnailCrop?, side: Int, edges: ThumbnailEdges? = nil) -> CGImage? {
        let width = Double(image.width), height = Double(image.height)
        guard width > 0, height > 0, side > 0 else { return nil }
        let crop = crop.flatMap { $0.valid ? $0 : nil } ?? ThumbnailCrop.centered(aspect: width / height)
        guard let context = Self.context(width: side, height: side) else { return nil }
        context.interpolationQuality = .high
        let edge = CGFloat(side), canvas = CGRect(x: 0, y: 0, width: edge, height: edge)
        let w = edge / crop.width, h = edge / crop.height
        let media = CGRect(x: -crop.x * w, y: -crop.y * h, width: w, height: h)
        // Quartz is bottom-up, while an editor crop uses the upright top-left.
        func quartz(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: edge - r.maxY, width: r.width, height: r.height) }
        if crop.padded {
            context.setFillColor(gray: 0, alpha: 1); context.fill(canvas)
            if crop.matte == .adaptive, let colors = edges ?? ThumbnailEdges(image) {
                let (first, last) = ThumbnailEdges.bands(media: media, canvas: canvas, horizontal: colors.horizontalBars)
                if !first.isEmpty { context.draw(colors.first, in: quartz(first)) }
                if !last.isEmpty { context.draw(colors.last, in: quartz(last)) }
            }
        }
        context.draw(image, in: quartz(media))
        return context.makeImage()
    }
    /// The top square (documents start at the top of the page).
    static func top(_ image: CGImage?, side: Int) -> CGImage? {
        guard let image, image.height > 0 else { return nil }
        return render(image, crop: .top(aspect: Double(image.width) / Double(image.height)), side: side)
    }
    /// The middle square of a picture file, decoded at just the size needed.
    static func image(_ source: CGImageSource?, side: Int, crop: ThumbnailCrop? = nil) -> CGImage? {
        guard let source, CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? Double) ?? Double(side)
        let height = (properties?[kCGImagePropertyPixelHeight] as? Double) ?? Double(side)
        guard width.isFinite, height.isFinite, width > 0, height > 0, side > 0 else { return nil }
        let zoom = crop.flatMap { $0.valid ? min(8, 1 / max($0.width, $0.height)) : nil } ?? 1
        let longest = Int(min(4096, ceil(Double(side) * max(width, height) / max(1, min(width, height)) * zoom)))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max(side, longest),
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return render(picture, crop: crop, side: side)
    }
}

/// Small thumbnails on disk: HEIC (JPEG where HEIC cannot be written), decoded at once.
enum ThumbnailCodec {
    static func encode(_ image: CGImage) -> Data? {
        for type in [UTType.heic, .jpeg] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length > 0 { return data as Data }
        }
        return nil
    }
    static func decode(_ data: Data, side: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...1024).contains(width), width == height, side == nil || side == width else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
