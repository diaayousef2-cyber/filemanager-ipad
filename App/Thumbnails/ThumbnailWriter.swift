import UIKit
import FileManagerCore

/// Puts rendered thumbnails on disk. They are encoded one after another in the background while the list is
/// scrolled, and written together once it rests, so the storage is not busy all the time. What waits is bounded:
/// a picture that finds no room is simply made again another time. Nothing of a closed library is written later
/// (`cancel`), and a deleted item's pictures do not come back.
@MainActor final class ThumbnailWriter {
    struct Item {
        let key: ThumbnailSlot, space: ThumbnailSpace, frames: [CGImage], duration: Double?, owner: ThumbnailOwner
        var bytes: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
    }
    private struct Packet: Sendable { let name: String, parts: [Data], key: ThumbnailSlot, space: ThumbnailSpace, owner: ThumbnailOwner; var bytes: Int { parts.reduce(0) { $0 + $1.count } } }
    private let encode: @Sendable (CGImage) -> Data?
    private let store: ThumbnailStore
    private let pixels: Int, quiet: Int
    private var waiting: [(name: String, item: Item)] = []
    private var packets: [Packet] = []
    /// Everything between `add` and the disk.
    private(set) var names: Set<String> = []
    private var held = 0
    /// The one being encoded; nil once it was cancelled meanwhile.
    private var current: (name: String, owner: ThumbnailOwner)?
    private var worker: Task<Void, Never>?
    private var encoding: Task<[Data]?, Never>?
    private var publishingOwner: ThumbnailOwner?
    private var writing: Task<Void, Never>?
    private var rushed = false

    /// - Parameters:
    ///   - pixels: bytes of decoded pictures that may wait.
    ///   - quiet: tenths of a second without a new picture before the encoded ones are written.
    init(store: ThumbnailStore, pixels: Int = DeviceBudget.bytes(24, 64), quiet: Int = 12,
         encode: @escaping @Sendable (CGImage) -> Data? = { ThumbnailCodec.encode($0) }) {
        self.store = store; self.pixels = pixels; self.quiet = quiet; self.encode = encode
    }

    func add(_ name: String, _ item: Item) {
        // Admit a single oversized live tile only when no decoded bytes are held,
        // never a second one while the first is already in the encoder.
        guard !item.frames.isEmpty, !names.contains(name), held == 0 || (held <= pixels && item.bytes <= pixels - held) else { return }
        names.insert(name); held += item.bytes; waiting.append((name, item))
        if worker == nil { worker = Task { await run() } }
    }
    /// Numeric metadata is already encoded. Share the same quiet period, lock cancellation
    /// and bounded queue as the images. Dropping a packet only costs another probe next launch.
    func addMetadata(_ data: Data, key: ThumbnailSlot, space: ThumbnailSpace, owner: ThumbnailOwner) {
        let name = "mpeg|" + owner.space + "|" + key.item + "|" + key.variant
        guard packets.count < 96, names.insert(name).inserted else { return }
        packets.append(Packet(name: name, parts: [data], key: key, space: space, owner: owner))
        if worker == nil { worker = Task { await run() } }
    }

    /// Without waiting for a rest: the app goes to the background, or someone needs the file.
    func hurry() { if worker != nil { rushed = true } }
    /// Returns once `name` is on disk (or was dropped).
    func finish(_ name: String) async {
        while names.contains(name), !Task.isCancelled {
            hurry()
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }
    /// Returns once no write is under way.
    func settled(where matches: (ThumbnailOwner) -> Bool = { _ in true }) async {
        if let publishingOwner, matches(publishingOwner) { await writing?.value }
    }
    func cancel(where matches: (ThumbnailOwner) -> Bool = { _ in true }) {
        if let publishingOwner, matches(publishingOwner) { writing?.cancel() }
        for entry in waiting where matches(entry.item.owner) { names.remove(entry.name); held -= entry.item.bytes }
        waiting.removeAll { matches($0.item.owner) }
        for packet in packets where matches(packet.owner) { names.remove(packet.name) }
        packets.removeAll { matches($0.owner) }
        if let now = current, matches(now.owner) { names.remove(now.name); current = nil; encoding?.cancel() }
    }

    private func run() async {
        defer { worker = nil; rushed = false }
        while true {
            if !waiting.isEmpty {
                let (name, item) = waiting.removeFirst(), frames = item.frames
                current = (name, item.owner)
                let encode = self.encode
                // A closed library or removed item must not spend another 299 frames on
                // an encode whose result can never be published. One codec call can finish.
                let job = Task.detached(executorPreference: BlockingThreads.at(.utility), priority: .utility) { () -> [Data]? in
                    var encoded: [Data] = []
                    encoded.reserveCapacity(frames.count)
                    for frame in frames {
                        guard !Task.isCancelled, let bytes = autoreleasepool(invoking: { encode(frame) }) else { return nil }
                        encoded.append(bytes)
                    }
                    return Task.isCancelled ? nil : encoded
                }
                encoding = job
                let parts = await job.value
                encoding = nil
                held -= item.bytes
                if current?.name == name {
                    if let parts, !parts.isEmpty { packets.append(Packet(name: name, parts: ThumbnailPacket(frames: parts, duration: item.duration).parts, key: item.key, space: item.space, owner: item.owner)) }
                    else { names.remove(name) }
                }
                current = nil
                if packets.count >= 96 || packets.reduce(0, { $0 + $1.bytes }) > 8 * 1_048_576 { await write() }
                continue
            }
            if packets.isEmpty { return }
            var rest = 0
            while rest < quiet, !rushed, waiting.isEmpty { try? await Task.sleep(for: .milliseconds(100)); rest += 1 }
            if waiting.isEmpty || rushed { await write() }
        }
    }
    private func write() async {
        let store = store
        while !packets.isEmpty {
            let packet = packets.removeFirst()
            let task = Task.detached(executorPreference: BlockingThreads.at(.utility), priority: .utility) { store.write(packet.parts, key: packet.key, in: packet.space) }
            publishingOwner = packet.owner; writing = task
            await task.value
            publishingOwner = nil; names.remove(packet.name)
        }
        writing = nil
    }
}
