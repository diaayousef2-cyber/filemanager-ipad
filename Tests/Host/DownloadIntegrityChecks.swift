import Foundation

/// Records actual writes to the persistent block store, not just the final contents.
private final class TracedPlainStore: BlockStore, @unchecked Sendable {
    let backing: PlainBlockStore
    private let lock = NSLock()
    private var written: [Int] = []
    var writes: [Int] { lock.withLock { written } }
    var publicIdentity: PublicFileIdentity? { backing.publicIdentity }
    init(_ backing: PlainBlockStore) { self.backing = backing }
    func write(block: Int, _ data: Data) throws {
        try backing.write(block: block, data)
        lock.withLock { written.append(block) }
    }
    func read(block: Int, length: Int) throws -> Data? { try backing.read(block: block, length: length) }
    func synchronize() throws { try backing.synchronize() }
    func close() { backing.close() }
}

/// Functional checks against the real HTTP transport and public file spool. The binary fixture
/// is the opaque continuation of one known initialized track, not an owner's media or account.
func integrityChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let size = 1 << 20, key = UUID().uuidString, seed = 43
    let first = Server.file(key, size, seed: seed, "etag=none&modified=0&drop=221009&drops=1&rate=500000") // slow enough that what was sent has arrived before the cut
    let same = Server.file(key, size, seed: seed, "etag=none&modified=0")
    let other = Server.file(key, size, seed: seed+1, "etag=none&modified=0")
    let spool = try PlainSpool(url: root.appendingPathComponent("video")), http = Server.http(4)
    defer { spool.close(); http.close() }
    let header = Data([0,0,0,8,102,116,121,112])
    try spool.append(header); _ = try spool.commit()
    let initPiece = StreamPlanPiece(url: same, range: nil, key: nil, sequence: 0, isInit: true, region: 0, duration: 0)
    func engine(_ url: URL, _ progress: StreamProgress) -> StreamTransfer {
        var segment = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 1, isInit: false, region: 0, duration: 180)
        segment.resourceLength = Int64(size); segment.wholeResource = true
        let plan = StreamPlan(format: .dash, source: same, tracks: [.init(role: .main, pieces: [initPiece,segment])], keys: [], live: false, duration: 180, quality: nil)
        return StreamTransfer(plan: plan, progress: progress, http: http, spools: [spool], connections: 4, recording: nil,
                              limits: .init(piece: 512, pool: 2048, exceptional: 4096), refresh: { _,_ in nil }, persist: { _,_ in }, report: { _ in })
    }
    var start = StreamProgress(tracks: 1)
    start.tracks[0].appended = 1; start.tracks[0].length = Int64(header.count); start.tracks[0].container = .fragmentedMP4
    let lost = engine(first, start)
    do { _ = try await lost.run(); expect(false, "Cut continuous track should not finish") } catch {}
    let saved = lost.snapshot.1, count = saved.tracks[0].wholePrefix ?? 0
    expect(count > 64 * 1024 && count < Int64(size) && saved.tracks[0].appended == 1, "Lost connection retained only a prefix, not a completed piece: \(count)")
    let changed = engine(other, saved)
    do { _ = try await changed.run(); expect(false, "Mismatched unversioned resume") } catch { expect(error is FileChanged, "Refused actual change, not a network failure: \(error)") }
    expect(try spool.reader().read(header.count+size) == header + Server.bytes(size,seed:seed).prefix(Int(count)), "Previous file intact after failed resume")
    let (_, finished) = try await engine(same, saved).run()
    expect(finished.tracks[0].appended == 2 && finished.tracks[0].wholePrefix == nil && spool.length == header.count+size, "Validated continuous track finishes once")
    expect(try spool.reader().read(header.count+size) == header + Server.bytes(size, seed:seed), "Exact output with a body 256 times its ordinary in-memory cap")
    note("  coherent real-HTTP track: retained \(count) B of \(size) B, no replacement accepted")

    // The complete first 64 KiB of each retained block agrees with the server. Only one
    // interior byte in a late block changed: an endpoint/sample comparison accepts the mix.
    let directSize = Int(BlockMap.size) * 3, local = MemoryStore(), original = Server.bytes(directSize, seed: 71)
    var resumed = FileCheckpoint(url: Server.file(UUID().uuidString, directSize, seed: 71, "etag=none&modified=0"), name: "fixture.bin")
    resumed.total = Int64(directSize); resumed.ranges = true; resumed.blocks = BlockMap(total: Int64(directSize))
    let chunk = Int(BlockMap.size)
    try local.write(block: 0, Data(original.prefix(chunk))); resumed.blocks?.insert(0)
    var late = Data(original[(chunk * 2)..<directSize]); late[100_003] ^= 1
    try local.write(block: 2, late); resumed.blocks?.insert(2)
    let snapshot = Box<FileCheckpoint?>(nil)
    do { _ = try await fetchFile(resumed.url, checkpoint: resumed, store: local, saved: snapshot); expect(false, "Mixed a sparse interior change") }
    catch { expect(error is FileChanged && snapshot.value?.blocks?.done == 2, "Interior change kept the old sparse map: \(error)") }
    expect(try local.read(block: 2, length: chunk) == late, "Changed input never overwrote retained bytes")
    // The matching case also needs proof at the persistent-write boundary:
    // complete retained blocks must be compared, never rewritten to "resume."
    let partialURL = root.appendingPathComponent("partial.bin")
    let existing = try PlainBlockStore(url: partialURL)
    try existing.write(block: 0, Data(original.prefix(chunk)))
    try existing.write(block: 2, Data(original[(chunk * 2)..<directSize]))
    try existing.synchronize()
    resumed.publicPayloadID = existing.publicIdentity
    existing.close()
    let traced = TracedPlainStore(try PlainBlockStore(url: partialURL, resuming: resumed))
    let statsKey = UUID().uuidString
    resumed.relink(Server.file(statsKey, directSize, seed: 71, "etag=none&modified=0"))
    let (replayed, _) = try await fetchFile(resumed.url, checkpoint: resumed, store: traced)
    if case .completed(let state) = replayed { expect(state.complete && traced.writes == [1], "Only the missing block touched storage: \(traced.writes)") }
    else { expect(false, "Coherent matching sparse replay did not complete") }
    let streamed = try await Server.stats(statsKey)
    expect(streamed.bytes == Int64(directSize) && streamed.requests == 1 && streamed.ranges == ["-"], "One coherent source interval")
    expect(try Data(contentsOf: partialURL) == original, "Persistent data is exactly the verified representation")

    let collector = PlayerCollector(state: .init(expected: 5), open: { _,_ in throw FMError.invalidData }, persist: { _ in }, report: { _ in })
    let response = await collector.receive(.init(frame:"local", event:"capacity"))
    expect(response.stop, "Over-capacity page player was stopped")
    do { _ = try await collector.done; expect(false,"Capacity error looked like normal completion") } catch {}
    await collector.sealInput(); try await collector.save(force:true)
    let data = try JSONEncoder().encode(await collector.durable)
    expect(try JSONDecoder().decode(CaptureState.self, from: data).needsReplay == true, "Checkpoint requires a clean replay after capacity failure")
    await collector.close()
    func sizeBytes(_ n: Int) -> [UInt8] { [21,14,7,0].map { UInt8(n >> $0 & 127) } }
    func frame(_ name: String, _ bytes: Data) -> Data { Data(name.utf8) + Data(sizeBytes(bytes.count) + [0,0]) + bytes }
    func stamp(_ n: UInt64) -> Data {
        Data("com.apple.streaming.transportStreamTimestamp".utf8) + Data([0]) + Data(stride(from:56,through:0,by:-8).map { UInt8(truncatingIfNeeded:n >> UInt64($0)) })
    }
    let fake = frame("APIC",stamp(99) + Data(repeating:0,count:131_021)), real = frame("PRIV",stamp(900_000))
    for (metadata,time) in [(fake,Int64(0)),(fake+real,Int64(441_000))] {
        let payload = Data([0x49,0x44,0x33,4,0,0]+sizeBytes(metadata.count)) + metadata + Data([255,241,80,128,1,127,252,0,0,0,0])
        expect(try PackedAudioSource(DataByteSource(payload)).next()?.dts == time,"Only a private timestamp frame sets the AAC time, not artwork")
    }
    let map = BlockMap(total: 16*BlockMap.size), workers: [RegionPlanner.Region] = [.init(cursor:0,end:16)]
    for value: Double in [.nan, .infinity, .greatestFiniteMagnitude, .leastNonzeroMagnitude] {
        let region = RegionPlanner.next(map:map,active:workers,rates:[value])?.region
        expect((1..<16).contains(region?.cursor ?? 0) && region?.end == 16, "All finite and extreme rates yield a legal split")
    }
}
