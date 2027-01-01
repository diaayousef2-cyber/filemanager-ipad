import SwiftUI
import FileManagerCore

/// Square thumbnails: in memory (sized by cost), on disk as small HEIC files at the cell's pixel
/// size (sealed for the private library, see `ThumbnailStore`), and made from the file only when
/// neither has them.
///
/// A cell shows a memory hit in the same frame it is configured, else a tiny copy of the last
/// picture it had, while the disk or the file is read off the main actor. Jobs are shared (the
/// visible cell, the prefetcher and a context-menu preview share one) and cancelled when nobody
/// waits any more, so fast scrolling leaves no work behind; making from the file queues on
/// `ThumbnailGate`, cells on screen first. Work that is stopped for a reason of its own (memory, another library
/// closing, a cleared cache) is asked for again by the cells that still show the item. Private images in memory are keyed by the session
/// (`presentationID`): a lock makes them unreachable even before `purge`.
///
/// What was made goes to disk in bursts, once scrolling rests (`ThumbnailWriter`). A file that cannot be drawn is
/// left alone for a while instead of being tried again with every appearance (`FailureMemory`).
///
/// Videos may have a chosen thumbnail (`ThumbnailChoice`): a still frame or a live loop of a few
/// frames, each with its own square crop. Live frames are rendered once, small, and kept like
/// stills; the tile flips them on one shared clock (`FlipbookClock`).
@MainActor final class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    let store: ThumbnailStore
    let writer: ThumbnailWriter
    let images = NSCache<NSString, UIImage>()
    /// Tiny copies (48 px) of recent pictures, kept longer than the pictures: what a cell shows
    /// while its picture is read again.
    let placeholders = NSCache<NSString, UIImage>()
    let flipbooks = NSCache<NSString, FrameSet>()
    let imageJobs = SharedJobs<UIImage>()
    let frameJobs = SharedJobs<FrameSet>()
    let pinnedJobs = SharedJobs<Void>()
    let dockReads = SharedJobs<UIImage>()
    let pinnedGate = ThumbnailAdmission(bytes: 2, jobs: 2)
    let decodeGate = ThumbnailAdmission(bytes: DeviceBudget.bytes(40, 96), jobs: DeviceBudget.thumbnailJobs)
    /// VLC decodes one file at a time, beside the gate, so that a folder of such films never holds up photos.
    let vlcGate = ThumbnailAdmission(bytes: 1, jobs: 1)
    var sealer: (session: UUID, value: ThumbnailSealer)?
    /// Files nothing could be drawn from, and when that was.
    private var failures = FailureMemory<String>()
    /// Tickets promoted whose work still runs.
    private var raised: Set<UUID> = []
    private var observer: NSObjectProtocol?

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        store = ThumbnailStore(root: caches.appendingPathComponent("Thumbnails", isDirectory: true))
        writer = ThumbnailWriter(store: store)
        images.totalCostLimit = DeviceBudget.thumbnailBytes
        placeholders.totalCostLimit = DeviceBudget.thumbnailBytes / 8
        placeholders.countLimit = 20_000
        flipbooks.totalCostLimit = DeviceBudget.loopBytes
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ThumbnailLoader.shared.writer.hurry() }
        }
    }
    func promote(_ ticket: UUID) {
        raised.insert(ticket)
        let gate = decodeGate, slow = vlcGate
        Task { await gate.promote(ticket); await slow.promote(ticket); await ThumbnailGate.shared.promote(ticket) }
    }

    // MARK: Asking

    func cached(_ entry: ExplorerEntry, bucket: Int, session: UUID) -> UIImage? { cached(ThumbnailName(entry, session), bucket) }
    func cached(_ name: ThumbnailName, _ bucket: Int) -> UIImage? { images.object(forKey: name.memory(.still(bucket)) as NSString) }
    /// The best still in memory: of this size, else a larger one, else the largest smaller one.
    private func atHand(_ name: ThumbnailName, _ bucket: Int) -> (image: UIImage, side: Int)? {
        if let exact = cached(name, bucket) { return (exact, bucket) }
        for side in ThumbnailPlan.standIns(for: bucket) { if let image = cached(name, side) { return (image, side) } }
        return nil
    }
    func placeholder(_ entry: ExplorerEntry, session: UUID) -> UIImage? { placeholders.object(forKey: ThumbnailName(entry, session).whole as NSString) }
    func cachedFrames(_ entry: ExplorerEntry, bucket: Int, session: UUID) -> FrameSet? { cachedFrames(entry, ThumbnailName(entry, session), bucket) }
    private func cachedFrames(_ entry: ExplorerEntry, _ name: ThumbnailName, _ bucket: Int) -> FrameSet? {
        flipbooks.object(forKey: name.memory(.live(Self.liveBucket(entry, bucket))) as NSString)
    }
    static func liveBucket(_ entry: ExplorerEntry, _ bucket: Int) -> Int { ThumbnailPlan.liveBucket(pixels: Double(bucket), frames: entry.thumbnail?.frames ?? 1, budget: DeviceBudget.livePixels) }
    /// What a cell can show in the frame it is configured. The names are worked out once.
    func seed(_ entry: ExplorerEntry, bucket: Int, session: UUID, allowLive: Bool) -> ThumbnailSeed {
        guard Self.supports(entry) else { return .empty }
        let hasLive = Self.live(entry), name = ThumbnailName(entry, session), found = atHand(name, bucket)
        let good = found.map { ThumbnailPlan.satisfies($0.side, bucket: bucket) } ?? false
        return ThumbnailSeed.resolve(live: allowLive && hasLive, still: good ? found?.image : nil,
            loop: hasLive ? cachedFrames(entry, name, bucket) : nil, placeholder: found?.image ?? placeholders.object(forKey: name.whole as NSString))
    }

    /// The square still of `entry` at `bucket` pixels. Cells on screen are urgent; prefetches not.
    func image(for entry: ExplorerEntry, bucket: Int, model: AppModel, urgent: Bool = true) async -> UIImage? {
        guard Self.supports(entry) else { return nil }
        let session = model.presentationID, name = ThumbnailName(entry, session), key = name.memory(.still(bucket))
        return await ask(imageJobs, key, name.owner, urgent: urgent, model: model, session: session, known: { self.images.object(forKey: key as NSString) }) { loader, model, ticket in
            await loader.makeImage(entry, name, bucket: bucket, model: model, session: session, ticket: ticket, urgent: urgent)
        }
    }
    /// How long a tile whose still could not be made waits before it asks again; nil: it does not.
    func pause(_ entry: ExplorerEntry, bucket: Int, session: UUID) -> TimeInterval? {
        failures.pause(ThumbnailName(entry, session).memory(.still(bucket)), now: Self.now)
    }
    /// The live frames of `entry` (nil when it has none or they cannot be made).
    func frames(for entry: ExplorerEntry, bucket: Int, model: AppModel) async -> FrameSet? {
        guard Self.live(entry), !ThumbnailPressure.shared.constrained else { return nil }
        let session = model.presentationID, bucket = Self.liveBucket(entry, bucket), name = ThumbnailName(entry, session), key = name.memory(.live(bucket))
        return await ask(frameJobs, key, name.owner, urgent: true, model: model, session: session, known: { self.flipbooks.object(forKey: key as NSString) },
                         wanted: { !ThumbnailPressure.shared.constrained }) { loader, model, ticket in
            await loader.makeFrames(entry, name, bucket: bucket, model: model, session: session, ticket: ticket)
        }
    }
    private typealias Making<Value> = @MainActor (ThumbnailLoader, AppModel, UUID) async -> Value?
    /// Asks until there is a picture or a failure, for as long as the caller is there and its library is open. Work
    /// stopped under it, which used to leave the tile without a picture until it was shown anew, starts again.
    private func ask<Value: Sendable>(_ jobs: SharedJobs<Value>, _ key: String, _ owner: ThumbnailOwner, urgent: Bool, model: AppModel, session: UUID,
                                      known: () -> Value?, wanted: () -> Bool = { true }, make: @escaping Making<Value>) async -> Value? {
        while true {
            if let value = known() { return value }
            guard !failures.holds(key, now: Self.now) else { return nil }
            let ticket = UUID()
            let answer = await jobs.answer(key, owner: owner, urgent: urgent, promote: { self.promote(ticket) }, work: work(key, model, session, ticket, make))
            guard answer.asksAgain(stillWanted: !Task.isCancelled && session == model.presentationID && wanted()) else { return answer.value }
        }
    }
    /// One attempt. Only what was really tried counts as a failure: not what was stopped, nor what another window
    /// began for a library it has left since.
    private func work<Value: Sendable>(_ key: String, _ model: AppModel, _ session: UUID, _ ticket: UUID, _ make: @escaping Making<Value>) -> @MainActor () async -> WorkAnswer<Value> {
        { [weak self, weak model] in
            guard let self, let model else { return .dropped }
            defer { self.settle(ticket) }
            if let value = await make(self, model, ticket) { self.failures.clear(key); return .made(value) }
            guard !Task.isCancelled, session == model.presentationID else { return .dropped }
            self.failures.note(key, now: Self.now)
            return .failed
        }
    }
    /// The gates forget a promotion that no gate needed: too many kept ones would push out those of waiting tiles.
    private func settle(_ ticket: UUID) {
        guard raised.remove(ticket) != nil else { return }
        let gate = decodeGate, slow = vlcGate
        Task { await gate.forget(ticket); await slow.forget(ticket); await ThumbnailGate.shared.forget(ticket) }
    }
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    struct Token { let key: String; let requester: UUID }
    /// Starts work for items about to scroll into view (`bucket`: their side in pixels).
    func prefetch(_ entry: ExplorerEntry, bucket: Int, model: AppModel) -> Token? {
        guard !ThumbnailPressure.shared.constrained, Self.supports(entry) else { return nil }
        let session = model.presentationID, name = ThumbnailName(entry, session), ticket = UUID()
        // UIKit prefetch is speculative. Never decode a whole flipbook for a tile that
        // might never appear. Its visible tile promotes the shared still request and
        // displays that result before asking for the more expensive animation.
        if Self.live(entry), cachedFrames(entry, name, bucket) != nil { return nil }
        let key = name.memory(.still(bucket))
        guard images.object(forKey: key as NSString) == nil, !failures.holds(key, now: Self.now) else { return nil }
        let requester = imageJobs.start(key, owner: name.owner, promote: { self.promote(ticket) }, work: work(key, model, session, ticket) { loader, model, ticket in
            await loader.makeImage(entry, name, bucket: bucket, model: model, session: session, ticket: ticket, urgent: false)
        })
        return requester.map { Token(key: key, requester: $0) }
    }
    func detach(_ token: Token) { imageJobs.detach(token.key, requester: token.requester) }
    func working(_ token: Token) -> Bool { imageJobs.waits(token.key, requester: token.requester) }

    // MARK: Forgetting

    /// Memory warning or lock: drop every image in memory, stop every job and forget the
    /// private library's sealing key. The disk keeps its (sealed) files.
    func memoryWarning() { ThumbnailPressure.shared.received(); purge() }
    func purge() { purgeImages(); writer.cancel(); sealer = nil }
    /// Memory only, keeping the sealing key.
    private func purgeImages() {
        imageJobs.cancelAll(); frameJobs.cancelAll(); pinnedJobs.cancelAll(); dockReads.cancelAll()
        images.removeAllObjects(); placeholders.removeAllObjects(); flipbooks.removeAllObjects(); failures.removeAll()
    }
    /// `retiring`: these pictures are of something gone or changed; otherwise tiles in view ask again.
    private func stopWork(retiring: Bool, where matches: (ThumbnailOwner) -> Bool) {
        writer.cancel(where: matches)
        imageJobs.cancel(retiring: retiring, where: matches); frameJobs.cancel(retiring: retiring, where: matches)
        pinnedJobs.cancel(retiring: retiring, where: matches); dockReads.cancel(retiring: retiring, where: matches)
    }
    /// A slot is stable across presentation edits; its variant header makes
    /// old results unreadable and a later cache publication replaces it. Do NOT
    /// race the newly selected choice by deleting its entire directory.
    func choiceChanged(_ entry: ExplorerEntry, session: UUID) {
        let owner = ThumbnailName(entry, session).owner
        stopWork(retiring: true) { $0 == owner }
    }
    /// A permanent deletion retires all variants of only those items.
    func forget(_ entries: [ExplorerEntry], model: AppModel) async {
        let wanted = entries.filter { Self.supports($0) }
        guard !wanted.isEmpty else { return }
        let session = model.presentationID
        let owners = Set(wanted.map { ThumbnailName($0, session).owner.identity })
        stopWork(retiring: true) { owners.contains($0.identity) }
        let sealed = wanted.contains { $0.vaultID != nil } ? await space(private: true, model: model) : nil
        let store = store
        let work = wanted.compactMap { entry -> (String, ThumbnailSpace)? in
            if entry.vaultID != nil { return sealed.map { (Self.item(entry), $0) } }
            return (Self.item(entry), .shared)
        }
        // A write already under way ends first, so nothing comes back after it was removed.
        await writer.settled()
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
    /// Capture the actual library now. A locked or replaced session is not the public namespace.
    private func maintenanceSpace(model: AppModel, origin: FileInteractionSession) async throws -> ThumbnailNamespace {
        try Task.checkCancellation()
        guard model.fileInteractionSession == origin else { throw FMError.locked }
        if !origin.privateMode { return ThumbnailSpace.shared.namespace }
        guard let access = model.privateAlbumSession, let current = await space(private: true, model: model),
              model.fileInteractionSession == origin, model.privateAlbumSession == access else { throw FMError.locked }
        return current.namespace
    }

    func clearDisk(model: AppModel, origin: FileInteractionSession) async throws {
        let access = model.privateAlbumSession, store = store
        let namespace = try await maintenanceSpace(model: model, origin: origin)
        guard model.fileInteractionSession == origin, !origin.privateMode || model.privateAlbumSession == access else { throw FMError.locked }
        // RAM hits can stay: this is a disk cache action. Cancel only producers belonging to this
        // realm, including the same unlocked library in another window.
        let tags: Set<String>
        if origin.privateMode {
            let peers = model.center.openWindows.filter { $0.inVault && $0.privateAlbumSession == access }
            tags = Set((peers.map(\.presentationID) + [model.presentationID]).map { "private." + $0.uuidString })
        } else { tags = ["public", "trash"] }
        stopWork(retiring: false) { tags.contains($0.space) }
        await writer.settled { tags.contains($0.space) }
        try Task.checkCancellation()
        guard model.fileInteractionSession == origin, !origin.privateMode || model.privateAlbumSession == access else { throw FMError.locked }
        try await BackgroundWork.run(priority: .utility) { try store.clear(in: namespace) }
    }
    func diskSize(model: AppModel, origin: FileInteractionSession) async throws -> Int64 {
        let access = model.privateAlbumSession, store = store
        let namespace = try await maintenanceSpace(model: model, origin: origin)
        let bytes = try await BackgroundWork.run(priority: .utility) { try store.size(in: namespace) }
        try Task.checkCancellation()
        guard model.fileInteractionSession == origin, !origin.privateMode || model.privateAlbumSession == access else { throw FMError.locked }
        return bytes
    }

}
