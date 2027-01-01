import Foundation

/// Plays like a page's player: loads what comes after its place in odd portions, and goes where it is told.
private struct PretendPlayer: Sendable {
    var picture: Data, sound: Data? = nil
    var length = 4.0, live = false, pace = 4
    /// Segments it leaves out the first so many times.
    var stubborn: [Int: Int] = [:]
    /// The picture it begins with, for the first segments, until it knows the network.
    var modest: Data?
    /// An advertisement in front, in a source of its own.
    var advertisement: Data?
    var frame = "main"

    private static func cut(_ data: Data) throws -> (header: Data, segments: [(data: Data, start: Double, end: Double)]) {
        var segmenter = MediaSegmenter(), header = Data(), segments: [(Data, Double, Double)] = []
        for piece in try segmenter.append(data) + segmenter.finish() {
            switch piece { case .header(_, let bytes): header = bytes; case .segment(let bytes, let start, let end): segments.append((bytes, start, end)) }
        }
        return (header, segments)
    }
    private func send(_ data: Data, buffer: Int, source: Int, duration: Double, to collector: PlayerCollector) async -> PlayerAnswer {
        var at = 0
        while at < data.count {
            let count = min(data.count - at, 1 + (at * 7919 + 1_500) % 9_000)
            let answer = await collector.receive(PlayerMessage(frame: frame, event: "data", buffer: buffer, source: source, duration: duration, data: data.subdata(in: at..<(at + count))))
            if answer.stop { return answer }
            at += count
        }
        return PlayerAnswer()
    }

    func play(from: Double, into collector: PlayerCollector) async throws {
        if let advertisement {
            _ = await collector.receive(PlayerMessage(frame: frame, event: "buffer", buffer: 1, source: 1))
            if await send(advertisement, buffer: 1, source: 1, duration: 2, to: collector).stop { return }
            _ = await collector.receive(PlayerMessage(frame: frame, event: "turn", duration: 2, buffered: 2))
        }
        var tracks = [try Self.cut(picture)]
        if let sound { tracks.append(try Self.cut(sound)) }
        for index in tracks.indices { _ = await collector.receive(PlayerMessage(frame: frame, event: "buffer", buffer: 10 + index, source: 2)) }
        let duration = live ? -1 : length
        for (index, track) in tracks.enumerated() where await send(track.header, buffer: 10 + index, source: 2, duration: duration, to: collector).stop { return }
        // Picture and sound are loaded each at its own pace.
        var places = tracks.map { _ in from }, left = stubborn, first = 2
        let modest = try self.modest.map(Self.cut)
        while true {
            try await Task.sleep(for: .milliseconds(pace))
            for (index, track) in tracks.enumerated() {
                guard let next = track.segments.firstIndex(where: { $0.end > places[index] + 0.05 }) else { continue }
                places[index] = track.segments[next].end
                if index == 0, let times = left[next], times > 0 { left[next] = times - 1; continue }
                if index == 0, let modest, first > 0 {
                    first -= 1
                    if await send(modest.header + modest.segments[min(next, modest.segments.count - 1)].data, buffer: 10, source: 2, duration: duration, to: collector).stop { return }
                    if first == 0, await send(track.header, buffer: 10, source: 2, duration: duration, to: collector).stop { return }
                    continue
                }
                if await send(track.segments[next].data, buffer: 10 + index, source: 2, duration: duration, to: collector).stop { return }
            }
            let answer = await collector.receive(PlayerMessage(frame: frame, event: "turn", duration: duration, buffered: places.min() ?? 0))
            if answer.stop { return }
            if let seek = answer.seek { places = places.map { _ in seek } }
        }
    }
}

func pageChecks() async throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FM_STREAMS"] ?? "Tests/Fixtures/Streams").appendingPathComponent("webm")
    func file(_ name: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(name)) }
    let picture = try file("video.webm"), sound = try file("sound.webm"), small = try file("small.webm"), fragments = try file("fragments.mp4")
    let page = URL(string: "https://videos.example/watch/7")!
    func section(_ name: String, _ body: @MainActor (Bench) async throws -> Void) async {
        if let only = ProcessInfo.processInfo.environment["FM_SECTION"], !name.contains(only) { return }
        let start = RateLimiter.clock()
        do { let bench = try await Bench(); await MainActor.run { bench.center.playerPatience = 0.3 }; try await body(bench); for run in await bench.center.running.values { run.task.cancel() } } catch { expect(false, "\(name): \(error)") }
        note(String(format: "  pages: \(name) %.2f s", RateLimiter.clock() - start))
    }
    @MainActor func movie(_ bench: Bench, _ id: UUID?, _ name: String) throws -> Movie {
        let item = try XCTUnwrap(bench.item(id))
        guard item.state == .completed, case .publicPath(let path)? = item.location, let data = bench.file(path) else { expect(false, "\(name): \(item)"); throw Missing() }
        if let keep = ProcessInfo.processInfo.environment["FM_KEEP_MOVIES"] { try? data.write(to: URL(fileURLWithPath: keep).appendingPathComponent(name + ".mp4")) }
        expect(bench.leftovers.isEmpty, "\(name): left \(bench.leftovers)")
        return try Movie(data)
    }
    var request = DownloadRequest(url: page, title: "Harbour", kind: .stream, mediaIntent: true); request.fromPlayer = true
    let plain = request

    await section("from the player") { bench in
        for (name, player, frames) in [("webm", PretendPlayer(picture: picture, sound: sound, advertisement: small), 120), ("one buffer", PretendPlayer(picture: fragments, advertisement: small), 120),
                                       ("left out twice", PretendPlayer(picture: picture, sound: sound, stubborn: [1: 2, 2: 1]), 120), ("small at first", PretendPlayer(picture: picture, sound: sound, modest: small), 120)] {
            bench.center.pagePlayer = { _, from, collector in try await player.play(from: from, into: collector) }
            var request = plain; request.title = "Harbour " + name; request.artwork = URL(string: Server.base + "/picture")
            request.captions = [ExtractedSubtitle(language: "en", name: "English", url: URL(string: Server.base + "/hls/a10/master/subs/s000.vtt")!)]
            request.url = page.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))
            let id = bench.center.enqueue(request); try await bench.done(id)
            let made = try movie(bench, id, "player " + name)
            expect(made.track("vide")?.samples == frames && abs((made.track("vide")?.seconds ?? 0) - 4) < 0.1 && made.track("soun") != nil && made.title && made.cover, "\(name): \(made.tracks) cover \(made.cover)")
            if name == "small at first" { expect(made.descriptions == 1, "The small beginning was replaced: \(made.descriptions) pictures sizes") }
            expect(bench.item(id)?.name == "Harbour \(name) (180p).mp4", "Name \(bench.item(id)?.name ?? "")")
        }
    }
    await section("stopped and continued") { bench in
        let places = Box<[Double]>([]), slow = PretendPlayer(picture: picture, sound: sound, pace: 250)
        bench.center.pagePlayer = { _, from, collector in places.value.append(from); try await slow.play(from: from, into: collector) }
        let id = try XCTUnwrap(bench.center.enqueue(plain))
        try await bench.until("a part") { (bench.item(id)?.received ?? 0) > 20_000 }
        bench.center.pause(id); try await bench.until("paused") { bench.item(id)?.state == .paused }
        let had = bench.item(id)?.received ?? 0; try await bench.relaunch(); bench.center.playerPatience = 0.3
        expect(bench.item(id)?.received == had && had > 0 && (bench.item(id)?.progress ?? 0) > 0.1, "Kept \(String(describing: bench.item(id)))")
        bench.center.pagePlayer = { _, from, collector in places.value.append(from); try await slow.play(from: from, into: collector) }
        bench.center.resume(id); try await bench.done(id)
        expect(places.value.count == 2 && places.value[0] == 0 && places.value[1] >= 0.9, "Went on at \(places.value)")
        expect(try movie(bench, id, "player continued").track("vide")?.samples == 120, "All pictures")
    }
    await section("what a player does not give") { bench in
        bench.center.pagePlayer = { _, from, collector in try await PretendPlayer(picture: picture, sound: sound, stubborn: [2: 99]).play(from: from, into: collector) }
        let id = try XCTUnwrap(bench.center.enqueue(plain)); try await bench.done(id)
        expect(bench.item(id)?.missingParts == true, "Says what is missing \(String(describing: bench.item(id)))")
        bench.center.skipMissingParts(id); try await bench.done(id)
        expect(try movie(bench, id, "player gap").track("vide")?.samples == 90 && bench.item(id)?.detail?.contains("missing") == true, "Without it: \(bench.item(id)?.detail ?? "")")
        // Encrypted media is not kept.
        var secret = fragments
        for place in secret.indices.dropLast(4) where secret[place..<(place + 4)].elementsEqual("avc1".utf8) { secret.replaceSubrange(place..<(place + 4), with: Data("encv".utf8)); break }
        let hidden = secret
        bench.center.pagePlayer = { _, _, collector in
            _ = await collector.receive(PlayerMessage(event: "buffer", buffer: 1, source: 1))
            _ = await collector.receive(PlayerMessage(event: "data", buffer: 1, source: 1, duration: 4, data: hidden)); try await Task.sleep(for: .seconds(30))
        }
        var other = plain; other.url = page.appendingPathComponent("drm"); let locked = bench.center.enqueue(other); try await bench.done(locked)
        if case .failed(let why)? = bench.item(locked)?.state { expect(why.contains("DRM") && bench.item(locked)?.received == 0, "Protected: \(why)") } else { expect(false, "Took encrypted media: \(String(describing: bench.item(locked)))") }
    }
    await section("encrypted after a clear beginning") { bench in
        var secret = fragments
        for place in secret.indices.dropLast(4) where secret[place..<(place + 4)].elementsEqual("avc1".utf8) { secret.replaceSubrange(place..<(place + 4), with: Data("encv".utf8)); break }
        let hidden = secret
        bench.center.pagePlayer = { _, _, collector in
            for (buffer, data) in [(1, fragments), (2, hidden)] {
                _ = await collector.receive(PlayerMessage(event: "buffer", buffer: buffer, source: 1))
                _ = await collector.receive(PlayerMessage(event: "data", buffer: buffer, source: 1, duration: 40, data: data))
            }
            try await Task.sleep(for: .seconds(30))
        }
        let id = try XCTUnwrap(bench.center.enqueue(plain)); try await bench.done(id)
        let size = (try? FileManager.default.attributesOfItem(atPath: bench.center.writer.folder(id).appendingPathComponent("t0").path)[.size] as? NSNumber)?.intValue ?? 0
        expect(bench.item(id)?.state.isFailure == true && bench.item(id)?.received == 0 && size == 0, "Nothing of it is kept: \(bench.item(id)?.received ?? -1), \(size) bytes")
    }
    await section("no room for what the player gives, private") { bench in
        try await bench.vault.setup(passcode: "2468"); await bench.center.openPrivate()
        let slow = PretendPlayer(picture: picture, sound: sound, pace: 200)
        bench.center.pagePlayer = { _, from, collector in try await slow.play(from: from, into: collector) }
        var hidden = plain; hidden.privately = true
        let id = try XCTUnwrap(bench.center.enqueue(hidden)); try await bench.until("a part") { (bench.item(id)?.received ?? 0) > 20_000 }
        StorageFaults.hook = { step in if case .synchronize(let url) = step, url.pathExtension == "t0" { throw POSIXError(.ENOSPC) } }
        bench.center.pause(id); try await bench.until("paused") { bench.center.running.isEmpty }
        StorageFaults.hook = nil
        bench.center.resume(id); try await bench.done(id)
        expect(bench.item(id)?.state == .completed, "Goes on with what was written: \(String(describing: bench.item(id)))")
        await bench.center.closePrivate(); await bench.vault.lock()
    }
    await section("live, and what had arrived") { bench in
        bench.center.pagePlayer = { _, from, collector in try await PretendPlayer(picture: picture, sound: sound, live: true, pace: 60).play(from: from, into: collector) }
        let id = try XCTUnwrap(bench.center.enqueue(plain))
        try await bench.until("live") { bench.item(id)?.live == true && (bench.item(id)?.received ?? 0) > 60_000 }
        bench.center.stopRecording(id); try await bench.done(id)
        expect((try movie(bench, id, "player live").track("vide")?.samples ?? 0) >= 30, "Recorded")
        bench.center.pagePlayer = { _, from, collector in try await PretendPlayer(picture: picture, sound: sound, pace: 300).play(from: from, into: collector) }
        var part = plain; part.url = page.appendingPathComponent("part"); let some = try XCTUnwrap(bench.center.enqueue(part))
        try await bench.until("a part") { (bench.item(some)?.received ?? 0) > 20_000 }
        bench.center.saveWhatArrived(some); try await bench.done(some)
        let samples = try movie(bench, some, "player part").track("vide")?.samples ?? 0; expect(samples >= 30 && samples < 120, "What had arrived: \(samples)")
    }
    await section("private, from the player") { bench in
        try await bench.vault.setup(passcode: "2468"); await bench.center.openPrivate()
        bench.center.pagePlayer = { _, from, collector in try await PretendPlayer(picture: picture, sound: sound, pace: 200).play(from: from, into: collector) }
        var hidden = plain; hidden.privately = true
        let id = try XCTUnwrap(bench.center.enqueue(hidden)); try await bench.until("a part") { (bench.item(id)?.received ?? 0) > 20_000 }
        await bench.center.closePrivate(); await bench.vault.lock()
        expect(bench.center.items.isEmpty && bench.leftovers.isEmpty, "Sealed")
        try await bench.vault.unlock(passcode: "2468"); await bench.center.openPrivate(); try await bench.done(id)
        guard case .vaultItem(let saved)? = bench.item(id)?.location else { expect(false, "Private \(String(describing: bench.item(id)))"); return }
        let reader = try await bench.vault.reader(for: saved), data = try reader.all(limit: 64 << 20); await bench.vault.release(reader)
        expect(try Movie(data).track("vide")?.samples == 120, "Private video"); await bench.center.closePrivate(); await bench.vault.lock()
    }
    await section("pages that name their video") { bench in
        let mega = 1 << 20, asked = Box(0)
        func findings(_ media: [PageMediaItem], _ change: (inout PageFindings) -> Void = { _ in }) -> PageFindings { var found = PageFindings(); found.title = "From a page"; found.media = media; change(&found); return found }
        @MainActor func read(_ found: PageFindings) { bench.center.pageReader = { _ in asked.value += 1; return found } }
        func lookup(_ name: String) -> DownloadRequest { var request = DownloadRequest(url: page.appendingPathComponent(name), kind: .stream, mediaIntent: true); request.lookup = true; return request }
        // The playlist with the qualities, not the short one of the advertisement.
        read(findings([PageMediaItem(url: Server.hls("clear/index.m3u8"), kind: .hls), PageMediaItem(url: Server.hls("a10/master/master.m3u8", "token=1"), kind: .hls), PageMediaItem(url: Server.file("teaser", mega, "name=x.mp4"), kind: .video)]))
        let stream = bench.center.enqueue(lookup("stream")); try await bench.done(stream)
        expect(try movie(bench, stream, "page stream").track("soun") != nil && bench.item(stream)?.name.hasPrefix("From a page (") == true, "Stream of a page: \(bench.item(stream)?.name ?? "")")
        // Files in several sizes: the one the settings ask for.
        bench.center.change { $0.quality = .hd }
        read(findings([360, 720, 1080].map { PageMediaItem(url: Server.file("size\($0)", mega + $0, "name=clip_\($0)p.mp4"), kind: .video, height: $0, group: "a", priority: 8) }))
        let sized = bench.center.enqueue(lookup("sizes")); try await bench.done(sized)
        expect(bench.item(sized)?.total == Int64(mega + 720) && bench.item(sized)?.name == "From a page (720p).mp4", "Size of a page: \(String(describing: bench.item(sized)))")
        // Nothing there, and nothing that may be saved.
        read(findings([])); let none = bench.center.enqueue(lookup("none")); try await bench.done(none)
        if case .failed(let why)? = bench.item(none)?.state { expect(why.contains("No video"), why) } else { expect(false, "Found nothing") }
        read(findings([]) { $0.protection = "Widevine" }); let locked = bench.center.enqueue(lookup("locked")); try await bench.done(locked)
        if case .failed(let why)? = bench.item(locked)?.state { expect(why.contains("Widevine"), why) } else { expect(false, "Protected") }
        // A player that builds the video in memory is asked for it.
        for id in [none, locked].compactMap({ $0 }) { bench.center.remove(id) }
        read(findings([]) { $0.player = true }); bench.center.pagePlayer = { _, from, collector in try await PretendPlayer(picture: picture, sound: sound).play(from: from, into: collector) }
        let played = bench.center.enqueue(lookup("played")); try await bench.done(played); expect(try movie(bench, played, "page player").track("vide")?.samples == 120, "Player of a page")
        // What such a player merely loads is not the video, and an address of it that is refused leads to the player too.
        read(findings([PageMediaItem(url: Server.file("scrap", mega, "name=part.mp4"), kind: .video, priority: 1)]) { $0.player = true })
        let scraps = bench.center.enqueue(lookup("scraps")); try await bench.done(scraps); expect(try movie(bench, scraps, "page scraps").track("vide")?.samples == 120, "Player, not its scraps")
        read(findings([PageMediaItem(url: URL(string: Server.base + "/signed?key=dead&size=\(mega)")!, kind: .video, priority: 8)]) { $0.player = true })
        let dead = bench.center.enqueue(lookup("dead")); try await bench.done(dead); expect(try movie(bench, dead, "page dead link").track("vide")?.samples == 120, "Player instead of a dead link")
        // An address that is a page after all is opened, natively.
        read(findings([PageMediaItem(url: Server.file("inside", mega, "name=in.mp4"), kind: .video, priority: 8)])); asked.value = 0
        let typed = bench.center.enqueue(DownloadRequest(url: URL(string: Server.base + "/page?link=key")!, mediaIntent: true)); try await bench.done(typed)
        expect(bench.item(typed)?.state == .completed && bench.item(typed)?.total == Int64(mega) && asked.value == 1, "A page as a file: \(String(describing: bench.item(typed)))")
    }
    await section("a link that ran out, from its page") { bench in
        let mega = 1 << 20, size = 6 * mega, asked = Box(0)
        func signed(_ uses: Int) -> URL { var parts = URLComponents(string: Server.base + "/go")!; parts.queryItems = [.init(name: "to", value: "/signed?key=renew&size=\(size)&rate=1500000&name=a.mp4"), .init(name: "uses", value: "\(uses)")]; return parts.url! }
        let fresh = signed(999)
        bench.center.pageReader = { _ in asked.value += 1; var found = PageFindings(); found.media = [PageMediaItem(url: fresh, kind: .video, priority: 8)]; return found }
        var request = DownloadRequest(url: signed(3), page: page, title: nil, mediaIntent: true); request.connections = 2
        let id = try XCTUnwrap(bench.center.enqueue(request))
        try await bench.until("some of it") { (bench.item(id)?.received ?? 0) > Int64(mega) || bench.item(id)?.state == .completed }
        bench.center.pause(id); try await bench.until("paused") { bench.item(id)?.state == .paused }
        bench.center.resume(id); try await bench.done(id)
        expect(bench.item(id)?.state == .completed, "Went on: \(String(describing: bench.item(id))), page read \(asked.value) times")
        if case .publicPath(let path)? = bench.item(id)?.location { expect(bench.file(path)?.count == size, "Whole") }
    }
}
