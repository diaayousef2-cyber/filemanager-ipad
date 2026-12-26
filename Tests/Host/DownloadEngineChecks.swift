import Foundation

/// Runs a file download against the supplied block store, or an in-memory store by default.
func fetchFile(_ url: URL, connections: Int = 8, checkpoint: FileCheckpoint? = nil, store: any BlockStore = MemoryStore(), limiters: [RateLimiter] = [], login: DownloadLogin? = nil,
               media: Bool = false, read: Box<Int64> = Box(0), saved: Box<FileCheckpoint?> = Box(nil), reports: Box<[TransferReport]> = Box([])) async throws -> (FileOutcome, FileTransfer) {
    let http = Server.http(connections, limiters: limiters, login: login)
    defer { http.close() }
    // What the engine has read: the server also counts what lay in buffers when a connection was closed.
    var used: FileTransfer?
    defer { if let used { read.value += used.lock.withLock { used.transferred } } }
    let transfer = FileTransfer(checkpoint: checkpoint ?? FileCheckpoint(url: url, name: "file"), http: http, connections: connections, mediaIntent: media, nameHint: nil,
                                makeStore: { _ in store }, persist: { saved.value = $0 }, progress: { reports.value.append($0) })
    used = transfer
    do { return (try await transfer.run(), transfer) } catch {
        saved.value = transfer.checkpoint
        if (error as? HTTPStatusError)?.status == 416 {
            // No part outside the file may ever be asked for: say which one it was.
            let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "key" }?.value ?? ""
            note("  416 for \(url.query ?? ""): asked \((try? await Server.stats(key))?.ranges ?? [])")
            note("  416 lanes: " + transfer.lock.withLock { transfer.lanes.map { "\($0.id):\($0.cursor)-\($0.end)/\($0.reach)+\($0.buffer.count)\($0.active ? "a" : "")\($0.racing ? "r" : "")" }.joined(separator: " ") + " tails \(transfer.state.tails ?? [:]) done \(transfer.state.done) of \(transfer.state.total ?? -1)" })
        }
        throw error
    }
}

private func whole(_ name: String, _ url: URL, size: Int, seed: Int = 1, connections: Int = 8, login: DownloadLogin? = nil, atMost: Double = 60) async -> Double {
    let store = MemoryStore(), start = RateLimiter.clock()
    do {
        let (outcome, _) = try await fetchFile(url, connections: connections, store: store, login: login)
        guard case .completed(let state) = outcome else { expect(false, "\(name): \(outcome)"); return 0 }
        expect(state.complete && state.total == Int64(size), "\(name): not complete, \(state.done) of \(state.total ?? -1)")
        expect(store.content(size) == Server.bytes(size, seed: seed), "\(name): other bytes")
    } catch { expect(false, "\(name): \(error)") }
    let seconds = RateLimiter.clock() - start
    expect(seconds < atMost, "\(name): took \(seconds) s")
    note(String(format: "  %@ %.2f s", name, seconds))
    return seconds
}

func engineChecks() async throws {
    try await integrityChecks()
    let mega = 1 << 20, key = UUID().uuidString
    // Sizes around the block length, and servers that answer in every usual way.
    for size in [0, 1, mega - 1, mega, mega + 1, 3 * mega, 20 * mega + 77] { _ = await whole("size \(size)", Server.file("\(key)s\(size)", size), size: size) }
    for (index, mode) in ["etag=weak", "etag=none", "etag=none&modified=0", "etag=flap", "ranges=0", "ranges=refuse", "ranges=unknown", "ranges=wrong", "ranges=short", "nolength=1",
                          "drop=400000", "drop=2500000&drops=6", "busy=3", "limit=3", "limit=2&over=403", "limit=2&over=429", "limit=3&over=drop", "digest=right"].enumerated() {
        let size = 12 * mega + 5
        // Without ranges a cut answer starts over; these servers cut only while they can be resumed.
        _ = await whole(mode, Server.file("\(key)m\(index)", size, seed: index + 2, mode), size: size, seed: index + 2)
    }
    let dropped = try await Server.stats("\(key)m10")
    expect(dropped.bytes < Int64(12 * mega) * 2, "Bytes of a cut connection are kept, not fetched again: \(dropped.bytes)")
    // A link that works for one request only.
    let once = 24 * mega
    _ = await whole("once", Server.file("\(key)once", once, "once=1&rate=30000000"), size: once)
    // Redirects to a place that closes after a few requests: the first address opens a new one.
    let target = Server.file("\(key)go", 16 * mega, "drop=3000000&drops=12").absoluteString.replacingOccurrences(of: "/file?", with: "/signed?")
    let go = URL(string: "\(Server.base)/go?key=\(key)&uses=4&to=" + target.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
    _ = await whole("redirect", go, size: 16 * mega)
    // Slow and silent connections: others take over, dead ones are made anew.
    _ = await whole("one slow connection", Server.file("\(key)slow", 16 * mega, "rate=8000000&slow=2&slowrate=30000"), size: 16 * mega, atMost: 20)
    _ = await whole("one silent connection", Server.file("\(key)stall", 16 * mega, "rate=8000000&stall=200000&stalls=2"), size: 16 * mega, atMost: 45)
    _ = await whole("sign-in", Server.file("\(key)auth", mega, "auth=basic"), size: mega, login: DownloadLogin(user: "ann", password: "se:cret"))
    let deniedLogins: [DownloadLogin?] = [nil, .init(user: "ann", password: "incorrect")]
    for (index, login) in deniedLogins.enumerated() {
        let place = "\(key)auth-denial-\(index)", began = RateLimiter.clock(), store = MemoryStore()
        do { _ = try await fetchFile(Server.file(place, mega, "auth=basic"), store: store, login: login); expect(false, "Got a protected file without valid credentials") }
        catch {
            let denied = error as? HTTPStatusError
            expect(denied?.status == 401 && denied?.wantsLogin == true, "Sign-in is asked for: \(error)")
        }
        let refused = try await Server.stats(place)
        expect(refused.bytes == 0 && store.content(mega).isEmpty && refused.requests == 1, "A refusal wrote no data and was not retried")
        expect(RateLimiter.clock() - began < 10, "A 401 must not wait for transport timeouts")
    }

    // Pages and playlists are not files.
    if case .page = try await fetchFile(Server.file("\(key)page", 9_000, "ctype=text/html"), media: true).0 {} else { expect(false, "A page was taken for media") }
    // Also where nobody spoke of media, if the name promises something else; not if the server names its page itself.
    func sent(_ name: String, _ more: String) async throws -> FileOutcome {
        let url = Server.file("\(key)sent\(name)\(more.count)", 9_000, "ctype=text/html" + more)
        return try await fetchFile(url, checkpoint: FileCheckpoint(url: url, name: name)).0
    }
    if case .page = try await sent("Backup.zip", "") {} else { expect(false, "A page was saved as an archive") }
    if case .page = try await sent("Letter.pdf", "") {} else { expect(false, "A page was saved as a PDF") }
    if case .completed = try await sent("notes.html", "") {} else { expect(false, "A page that was asked for") }
    if case .completed = try await sent("Backup.zip", "&name=index.html") {} else { expect(false, "A page the server names") }
    if case .manifest(.hls) = try await fetchFile(Server.hls("clear/index.m3u8")).0 {} else { expect(false, "A playlist was taken for a file") }

    try await limitChecks(key)
}

/// Speed limits, the map and a full disk: what depends on when exactly bytes come, so it is done several times.
func limitChecks(_ key: String) async throws {
    let mega = 1 << 20
    // Limits: one for all, one alone, changed on the way.
    let limiter = RateLimiter(rate: 4_000_000), start = RateLimiter.clock(), read = Box<Int64>(0)
    _ = try await fetchFile(Server.file("\(key)limit", 12 * mega, "rate=1500000"), limiters: [limiter], read: read)
    let asked = try await Server.stats("\(key)limit")
    note("  limit: \(read.value) bytes read, \(asked.requests) requests, \(RateLimiter.clock() - start) s")
    let seconds = RateLimiter.clock() - start
    // 0.25 s of the rate may come at once, and what each of eight connections read last (half a megabyte) is not waited for.
    expect((1.7...5.0).contains(seconds), "12 MB at 4 MB/s took \(seconds) s")
    let loose = RateLimiter(rate: 200_000), began = RateLimiter.clock()
    Task { try await Task.sleep(for: .seconds(1.5)); loose.rate = 0 }
    _ = try await fetchFile(Server.file("\(key)limit2", 12 * mega), limiters: [loose])
    expect(RateLimiter.clock() - began < 6, "A lifted limit works at once")

    // Progress never runs backwards or past the end, and the map tells where each connection is.
    let reports = Box<[TransferReport]>([])
    let url = Server.file("\(key)map", 24 * mega, "rate=3000000"), http = Server.http()
    defer { http.close() }
    let store = MemoryStore()
    let transfer = FileTransfer(checkpoint: FileCheckpoint(url: url, name: "f"), http: http, connections: 6, mediaIntent: false, nameHint: nil,
                                makeStore: { _ in store }, persist: { _ in }, progress: { reports.value.append($0) })
    let work = Task { try await transfer.run() }
    try await Task.sleep(for: .milliseconds(900))
    let map = transfer.map(cells: 24)
    expect(map.cells.count == 24 && map.lanes.count == 6 && map.lanes.allSatisfy { $0.start <= $0.end && $0.end <= 1 }, "Map: \(map)")
    _ = try await work.value
    let list = reports.value
    expect(list.count >= 2 && zip(list, list.dropFirst()).allSatisfy { $0.transferred <= $1.transferred }, "Reports \(list.count)")
    expect(list.allSatisfy { $0.received <= Int64(24 * mega) } && list.map(\.connections).max() == 6, "Connections \(list.map(\.connections))")

    // A full disk keeps the durable part.
    let full = MemoryStore(); full.failAfter = 5
    let kept = Box<FileCheckpoint?>(nil)
    do { _ = try await fetchFile(Server.file("\(key)full", 12 * mega), connections: 2, store: full, saved: kept); expect(false, "A full disk went unnoticed") }
    catch { expect(TransferProblem.isStorageFull(error), "Full disk: \(error)") }
    full.failAfter = nil
    let (outcome, _) = try await fetchFile(Server.file("\(key)full", 12 * mega), checkpoint: kept.value, store: full)
    if case .completed = outcome { expect(full.content(12 * mega) == Server.bytes(12 * mega), "Bytes after a full disk") } else { expect(false, "Did not go on after a full disk") }
}

/// Stops at random moments, goes on from the checkpoint, with every kind of validator.
func resumeChecks(seed: UInt64) async throws {
    var random = Random(state: seed)
    let mega = 1 << 20
    for (index, mode) in ["", "etag=weak", "etag=none", "etag=none&modified=0", "etag=flap", "drop=700000"].enumerated() {
        let size = 18 * mega + random.int(0...mega), key = UUID().uuidString, url = Server.file(key, size, seed: 40 + index, mode + (mode.isEmpty ? "" : "&") + "rate=4000000")
        let store = MemoryStore(), read = Box<Int64>(0)
        var state = FileCheckpoint(url: url, name: "f"), stops = 0
        var comparisonBudget: Int64 = 0
        let needsReplay = mode == "etag=weak" || mode == "etag=none&modified=0" || mode == "etag=flap"
        while stops < 12 {
            let saved = Box<FileCheckpoint?>(nil), from = state
            if needsReplay { comparisonBudget += from.claimedExtent }
            let lanes = random.int(1...8)
            let work = Task {
                do { return try await fetchFile(url, connections: lanes, checkpoint: from, store: store, read: read, saved: saved) }
                catch { expect(Task.isCancelled, "\(mode): ended by itself: \(error)"); throw error }
            }
            // The checkpoint also has to survive being written and read.
            try await Task.sleep(for: .milliseconds(random.int(150...900)))
            work.cancel()
            do { let (outcome, _) = try await work.value; if case .completed(let done) = outcome { state = done; break } }
            catch { expect(error is CancellationError, "\(mode): \(error)"); state = try JSONDecoder().decode(FileCheckpoint.self, from: JSONEncoder().encode(saved.value ?? from)) }
            stops += 1
        }
        if !state.complete, needsReplay { comparisonBudget += state.claimedExtent }
        if !state.complete, case .completed(let done) = try await fetchFile(url, checkpoint: state, store: store, read: read).0 { state = done }
        expect(state.complete && store.content(size) == Server.bytes(size, seed: 40 + index), "Resume \(mode): other bytes after \(stops) stops")
        // Stable validators pay no replay budget. Unversioned replies may reread at most
        // their saved extents for verification plus the same bounded transport overhead.
        expect(read.value < Int64(size) * 13 / 10 + comparisonBudget, "Resume \(mode): \(read.value) bytes, size \(size), verification budget \(comparisonBudget)")
        note("  resume \(mode.isEmpty ? "strong" : mode): \(stops) stops, \(String(format: "%.2f", Double(read.value) / Double(size))) times the size")
    }

    func half(_ url: URL, _ store: MemoryStore) async throws -> FileCheckpoint {
        let saved = Box<FileCheckpoint?>(nil)
        let work = Task { try await fetchFile(url, connections: 4, store: store, saved: saved) }
        try await Task.sleep(for: .milliseconds(1_200)); work.cancel(); _ = try? await work.value
        return saved.value ?? FileCheckpoint(url: url, name: "f")
    }
    // Another version of the file is refused, whatever the server tells about it, and nothing saved is lost.
    for mode in ["", "etag=none", "etag=none&modified=0&hush=1", "etag=weak&hush=1", "ranges=0"] {
        let size = 16 * mega, key = UUID().uuidString, store = MemoryStore()
        let state = try await half(Server.file(key, size, "rate=2500000&change=4&" + mode), store)
        expect(state.saved > 0, "Nothing saved to compare (\(mode))")
        do { _ = try await fetchFile(Server.file(key, size, "rate=2500000&change=0&" + mode), checkpoint: { var s = state; s.url = Server.file(key, size, "change=0&" + mode); return s }(), store: store); expect(false, "Mixed two versions (\(mode))") }
        catch { expect(error is FileChanged, "Changed file (\(mode)): \(error)") }
    }
    // Stopped while the saved bytes are being compared: a stop like any other, and nothing is lost.
    for wait in stride(from: 20, through: 300, by: 40) {
        let size = 16 * mega, store = MemoryStore(), saved = Box<FileCheckpoint?>(nil)
        let state = try await half(Server.file(UUID().uuidString, size, "rate=2500000&etag=none&modified=0"), store)
        let work = Task { try await fetchFile(state.url, checkpoint: state, store: store, saved: saved) }
        try await Task.sleep(for: .milliseconds(wait)); work.cancel()
        do { _ = try await work.value } catch { expect(error is CancellationError, "Stopped after \(wait) ms: \(error)") }
        expect((saved.value ?? state).saved >= state.saved, "A stop after \(wait) ms lost bytes")
    }
    // A new link: the same file goes on, another one is refused, the tags may differ.
    let size = 16 * mega, store = MemoryStore()
    var state = try await half(Server.file(UUID().uuidString, size, seed: 5, "rate=2500000"), store)
    state.relink(Server.file("other", size, seed: 6))
    do { _ = try await fetchFile(state.url, checkpoint: state, store: store); expect(false, "Took another file for the same") }
    catch { expect((error as? FileChanged)?.relinked == true, "Other file: \(error)") }
    let place = UUID().uuidString
    state.relink(Server.file(place, size, seed: 5, "etag=weak"))
    let read = Box<Int64>(0)
    if case .completed = try await fetchFile(state.url, checkpoint: state, store: store, read: read).0 {
        expect(store.content(size) == Server.bytes(size, seed: 5), "New link: other bytes")
        let bytes = read.value
        expect(bytes == Int64(size), "One coherent comparison with the replacement, not sparse samples: \(bytes)")
    } else { expect(false, "New link did not finish") }
    // So little is there that no block is whole: these bytes are compared too, or two files would end up in one.
    for (index, mode) in ["another file", "the same file", "changed, without a word"].enumerated() {
        let few = MemoryStore(), place = UUID().uuidString, plain = "etag=none&modified=0&rate=150000"
        var part = try await half(Server.file(place, size, seed: 7, plain), few)
        expect(part.done == 0 && part.saved > 100_000, "Only parts of blocks: \(part.done) \(part.saved)")
        if index < 2 { part.relink(Server.file(UUID().uuidString, size, seed: index == 0 ? 8 : 7, "etag=none&modified=0")) } else { part.url = Server.file(place, size, seed: 9, "etag=none&modified=0") }
        do {
            _ = try await fetchFile(part.url, checkpoint: part, store: few)
            expect(index == 1 && few.content(size) == Server.bytes(size, seed: 7), "Parts of blocks, \(mode): \(few.content(size) == Server.bytes(size, seed: index == 2 ? 9 : 8) ? "started over" : "two files in one")")
        } catch { expect(index != 1 && error is FileChanged, "Parts of blocks, \(mode): \(error)") }
    }
    // Bytes that went bad on the iPad are noticed where they are compared.
    let bad = MemoryStore()
    let damaged = try await half(Server.file(UUID().uuidString, size, "rate=2500000&etag=none&modified=0"), bad)
    if let last = damaged.blocks?.lastPresent {
        bad.damage(last)
        do { _ = try await fetchFile(damaged.url, checkpoint: damaged, store: bad); expect(false, "Damaged bytes went unnoticed") } catch { expect(error is FileChanged, "Damage: \(error)") }
    }
}

/// What the connections do, twice a second: DownloadChecks 1 1 trace.
func trace() async throws {
    let store = MemoryStore(), http = Server.http(), url = Server.file(UUID().uuidString, 16 << 20, "rate=8000000&slow=2&slowrate=30000")
    let transfer = FileTransfer(checkpoint: FileCheckpoint(url: url, name: "f"), http: http, connections: 8, mediaIntent: false, nameHint: nil, makeStore: { _ in store }, persist: { _ in }, progress: { _ in })
    let watch = Task {
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(500))
            print(transfer.lock.withLock { transfer.lanes.map { "\($0.id):\($0.active ? "a" : "-")\($0.open ? "o" : "-")\($0.answered ? "r" : "-")\($0.racing ? "R" : "")[\($0.cursor)-\($0.end)]\(Int($0.rate / 1000))k" }.joined(separator: " ") + " pace \(Int(transfer.pace / 1000))k done \(transfer.state.blocks?.done ?? 0)" })
        }
    }
    _ = try await transfer.run(); watch.cancel()
}

/// Seconds for typical servers, for comparing engines: DownloadChecks 1 1 speed.
func speedBench() async throws {
    let mega = 1 << 20
    for (name, size, mode, stop) in [("local, 200 MB", 200, "", 0.0), ("2 MB/s a connection, 48 MB", 48, "rate=2000000", 0), ("one connection slow", 48, "rate=2000000&slow=3&slowrate=40000", 0),
                               ("cut every 3 MB", 48, "rate=2000000&drop=3000000", 0), ("cut every 700 KB", 48, "rate=2000000&drop=700000", 0), ("no validator", 48, "rate=2000000&etag=none&modified=0", 0), ("at most 4 connections", 48, "rate=2000000&limit=4", 0),
                               ("stopped 3 times", 48, "rate=2000000", 0.8), ("stopped 3 times, no validator", 48, "rate=2000000&etag=none&modified=0", 0.8)] {
        let key = UUID().uuidString, url = Server.file(key, size * mega, mode), store = MemoryStore(), read = Box<Int64>(0)
        var state = FileCheckpoint(url: url, name: "f"), start = RateLimiter.clock()
        if stop > 0 {
            for _ in 0..<3 {
                let saved = Box<FileCheckpoint?>(nil), from = state
                let work = Task { try await fetchFile(url, checkpoint: from, store: store, read: read, saved: saved) }
                try await Task.sleep(for: .seconds(stop)); work.cancel(); _ = try? await work.value; state = saved.value ?? state
            }
            start = RateLimiter.clock()
        }
        let kept = state.saved, last = state
        _ = try await fetchFile(url, checkpoint: last, store: store, read: read)
        let seconds = RateLimiter.clock() - start, stats = try await Server.stats(key)
        expect(store.content(size * mega) == Server.bytes(size * mega), "\(name): other bytes")
        print(name.padding(toLength: 34, withPad: " ", startingAt: 0) + String(format: " %6.2f s, %d connections at once, %.2f x sent, %.2f x received", seconds, stats.peak, Double(stats.bytes) / Double(size * mega), Double(read.value) / Double(size * mega)) + (stop > 0 ? String(format: ", %.0f %% kept", Double(kept) / Double(size * mega) * 100) : ""))
    }
}
