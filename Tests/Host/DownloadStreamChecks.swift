import Foundation

/// What a joined file holds, read box by box.
struct Movie {
    var tracks: [(handler: String, samples: Int, seconds: Double, language: String)] = []
    var text = "", title = false, cover = false
    /// Kinds of picture in the first track.
    var descriptions = 0
    init(_ data: Data) throws {
        func children(_ data: Data) throws -> [(type: String, body: Data)] { try MP4ByteReader.children(data).map { ($0.type, $0.payload) } }
        for (type, body) in try children(data) where type == "moov" {
            for (type, body) in try children(body) {
                if type == "udta" { title = body.range(of: Data([0xA9, 0x6E, 0x61, 0x6D])) != nil; cover = body.range(of: Data("covr".utf8)) != nil }
                guard type == "trak" else { continue }
                var handler = "", samples = 0, seconds = 0.0, language = "", sizes: [Int] = [], offset = 0
                func walk(_ data: Data) throws {
                    for (type, body) in try children(data) {
                        let b = body.startIndex
                        func u32(_ at: Int) -> Int { Int(body[b + at]) << 24 | Int(body[b + at + 1]) << 16 | Int(body[b + at + 2]) << 8 | Int(body[b + at + 3]) }
                        switch type {
                        case "mdia", "minf", "stbl": try walk(body)
                        case "hdlr": handler = String(decoding: body[(b + 8)..<(b + 12)], as: UTF8.self)
                        case "mdhd":
                            seconds = Double(u32(28)) / Double(max(1, u32(20)))
                            let packed = u32(32) >> 16; language = String([10, 5, 0].map { Character(UnicodeScalar(UInt8((packed >> $0) & 31) + 0x60)) })
                        case "stsd": if descriptions == 0 { descriptions = u32(4) }
                        case "stsz": samples = u32(8); sizes = u32(4) == 0 ? (0..<samples).map { u32(12 + $0 * 4) } : []
                        case "co64": offset = u32(12)
                        default: break
                        }
                    }
                }
                try walk(body)
                tracks.append((handler, samples, seconds, language))
                if handler == "sbtl" {
                    for size in sizes { if size > 2 { text += String(decoding: data[(data.startIndex + offset + 2)..<(data.startIndex + offset + size)], as: UTF8.self) + "|" }; offset += size }
                }
            }
        }
    }
    func track(_ handler: String) -> (handler: String, samples: Int, seconds: Double, language: String)? { tracks.first { $0.handler == handler } }
}

private func section(_ name: String, _ body: @MainActor (Bench) async throws -> Void) async {
    if let only = ProcessInfo.processInfo.environment["FM_SECTION"], !name.contains(only) { return }
    let start = RateLimiter.clock()
    do { let bench = try await Bench(); try await body(bench); for run in await bench.center.running.values { run.task.cancel() } }
    catch { expect(false, "\(name): \(error)") }
    note(String(format: "  streams: \(name) %.2f s", RateLimiter.clock() - start))
}

func streamChecks() async throws {
    let keep = ProcessInfo.processInfo.environment["FM_KEEP_MOVIES"].map { URL(fileURLWithPath: $0) }
    @MainActor func movie(_ bench: Bench, _ id: UUID?, _ name: String) throws -> Movie {
        let item = try XCTUnwrap(bench.item(id))
        guard item.state == .completed, case .publicPath(let path)? = item.location, let data = bench.file(path) else { expect(false, "\(name): \(item)"); throw Missing() }
        if let keep { try? FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true); try? data.write(to: keep.appendingPathComponent(name + ".mp4")) }
        expect(bench.leftovers.isEmpty, "\(name): left \(bench.leftovers)")
        return try Movie(data)
    }
    func stream(_ url: URL, _ title: String, page: URL? = nil, selection: StreamSelection? = nil) -> DownloadRequest {
        DownloadRequest(url: url, page: page, title: title, kind: .stream, mediaIntent: true, selection: selection)
    }

    await section("one file with subtitles") { bench in
        bench.center.change { $0.subtitles = .all }
        let id = bench.center.enqueue(stream(Server.hls("a10/master/master.m3u8", "token=1&uses=2"), "Harbour: Episode 1"))
        try await bench.done(id)
        let made = try movie(bench, id, "master")
        expect(made.track("vide")?.samples ?? 0 > 20 && made.track("soun") != nil && made.title, "Tracks \(made.tracks)")
        expect(made.text.contains("Line 0") && made.text.contains("Line 1") && made.track("sbtl")?.language == "eng", "Subtitles inside: \(made.text) \(made.tracks)")
        let names = try FileManager.default.contentsOfDirectory(atPath: bench.store.root.appendingPathComponent("Downloads").path); expect(names.count == 1, "One file: \(names)")
        bench.center.change { $0.subtitlePlace = .beside }
        let two = bench.center.enqueue(stream(Server.hls("a10/master/master.m3u8", "token=1"), "Second")); try await bench.done(two)
        expect(try movie(bench, two, "beside").text.isEmpty, "Subtitles beside it")
        let files = try FileManager.default.contentsOfDirectory(atPath: bench.store.root.appendingPathComponent("Downloads").path).filter { $0.hasPrefix("Second") }
        expect(files.contains { $0.hasSuffix(".en.vtt") } && files.count == 2, "Beside: \(files)")
    }
    await section("formats") { bench in
        for (name, path) in [("smooth", "smooth/film.ism/Manifest"), ("clear", "clear/index.m3u8"), ("aes", "aes/index.m3u8"), ("fmp4", "fmp4/index.m3u8"), ("dash", "dash/manifest.mpd"), ("dash list", "dash/manifest-list.mpd")] {
            let id = bench.center.enqueue(stream(Server.hls(path), name)); try await bench.done(id)
            let made = try movie(bench, id, name); expect(made.track("vide")?.samples ?? 0 > 0 && made.track("vide")?.seconds ?? 0 > 0.5, "\(name): \(made.tracks)")
        }
    }
    await section("interrupted, new addresses") { bench in
        let url = Server.hls("a10/h264ts/index.m3u8", "token=1&rate=60000")
        let id = try XCTUnwrap(bench.center.enqueue(stream(url, "Paused")))
        bench.center.setConnections(1, for: id)
        try await bench.until("one piece") { (bench.item(id)?.pieces?.done ?? 0) >= 1 }
        bench.center.pause(id); try await bench.until("paused") { bench.item(id)?.state == .paused }
        let done = bench.item(id)?.pieces?.done ?? 0
        try await bench.relaunch(); expect(bench.item(id)?.pieces?.done == done && done > 0, "Kept pieces \(String(describing: bench.item(id)))")
        // Another video at the new address is refused; the same one goes on.
        bench.center.relink(id, to: Server.hls("a10/h264ts/index.m3u8", "token=1&alter=1")); try await bench.done(id)
        expect(bench.item(id)?.state == .changed, "Another video: \(String(describing: bench.item(id)))")
        let fresh = Server.hls("a10/h264ts/index.m3u8", "token=1"); bench.center.relink(id, to: fresh); try await bench.done(id)
        let made = try movie(bench, id, "relinked"); expect(made.track("vide") != nil, "Relinked \(made.tracks)")
    }
    await section("missing parts") { bench in
        let id = try XCTUnwrap(bench.center.enqueue(stream(Server.hls("a10/h264ts/index.m3u8", "token=1&gone=\(lastPiece("a10/h264ts"))"), "Gap")))
        try await bench.done(id); expect(bench.item(id)?.missingParts == true && (bench.item(id)?.pieces?.done ?? 0) > 0, "Says what is missing: \(String(describing: bench.item(id)))")
        bench.center.skipMissingParts(id); try await bench.done(id)
        let made = try movie(bench, id, "gap"); expect(made.track("vide") != nil && bench.item(id)?.detail?.contains("missing") == true, "Without it: \(bench.item(id)?.detail ?? "")")
        let part = try XCTUnwrap(bench.center.enqueue(stream(Server.hls("a10/h264ts/index.m3u8", "token=1&gone=\(lastPiece("a10/h264ts"))"), "Part")))
        try await bench.done(part); bench.center.saveWhatArrived(part); try await bench.done(part)
        expect(try movie(bench, part, "part").track("vide") != nil, "What had arrived")
    }
    await section("empty parts") { bench in
        // A part that arrives empty is as lost as one that is refused, and is not asked for again and again.
        let start = RateLimiter.clock()
        let id = try XCTUnwrap(bench.center.enqueue(stream(Server.hls("a10/h264ts/index.m3u8", "token=1&empty=\(lastPiece("a10/h264ts"))"), "Empty")))
        try await bench.done(id); expect(bench.item(id)?.missingParts == true, "Says what is missing: \(String(describing: bench.item(id)))")
        expect(RateLimiter.clock() - start < 30, "Took \(RateLimiter.clock() - start) s to say so")
        bench.center.skipMissingParts(id); try await bench.done(id)
        expect(try movie(bench, id, "empty").track("vide") != nil, "Without the empty part")
    }
    await section("odd answers") { bench in
        // One answer that does not fit is no reason to end a download, however many are under way.
        for (odd, connections) in [("whole", 8), ("short", 8), ("wrong", 1), ("wrong", 8)] {
            var request = stream(Server.hls("a10/h264ts/index.m3u8", "token=1&odd=\(odd)"), "Odd \(odd) \(connections)"); request.connections = connections
            let id = bench.center.enqueue(request); try await bench.done(id)
            let plain = bench.center.enqueue(stream(Server.hls("a10/h264ts/index.m3u8", "token=1"), "Plain \(odd) \(connections)")); try await bench.done(plain)
            let made = try movie(bench, id, "odd \(odd)"), whole = try movie(bench, plain, "plain")
            expect(made.track("vide")?.samples == whole.track("vide")?.samples && made.track("vide") != nil, "\(odd): \(made.tracks)")
        }
    }
    await section("many at once") { bench in
        let key = UUID().uuidString, start = RateLimiter.clock()
        bench.center.change { $0.connections = 12 }
        let id = try XCTUnwrap(bench.center.enqueue(stream(URL(string: "\(Server.base)/many.m3u8?key=\(key)&count=60&rate=400000")!, "Many")))
        try await bench.done(id)
        let made = try movie(bench, id, "many"), peak = try await Server.stats(key).peak
        note(String(format: "  60 parts, at most %d at once, %.2f s", peak, RateLimiter.clock() - start))
        expect(peak > 6 && peak <= 13, "As many at once as the settings say: \(peak)")
        // 24 pictures and 45 packets of sound (2.09 s) in each.
        expect(made.track("vide")?.samples == 1440 && made.track("soun")?.samples == 2700 && abs((made.track("vide")?.seconds ?? 0) - 125.4) < 0.3, "Every part once: \(made.tracks)")
    }
    await section("progress of joining") { _ in
        let told = Box<[Double]>([]), joined = JoinProgress(total: 2_000_000) { told.value.append($0) }
        for _ in 0..<2 { let source = joined.counting(DataByteSource(Data(count: 1_000_000))); while try !source.read(777).isEmpty {} }
        expect(told.value.count > 50 && told.value.count <= 100 && zip(told.value, told.value.dropFirst()).allSatisfy { $0 < $1 } && told.value.last! > 0.97 && told.value.last! < 1, "\(told.value.count) reports")
    }
    await section("broadcasts") { bench in
        for (name, path) in [("a part is gone", "live.m3u8"), ("dash", "live.mpd")] {
            var request = stream(URL(string: "\(Server.base)/\(path)?key=\(UUID().uuidString)")!, name); request.record = true
            let id = try XCTUnwrap(bench.center.enqueue(request)); try await bench.done(id)
            let made = try movie(bench, id, name)
            expect(abs((made.track("vide")?.seconds ?? 0) - 4) < 0.3, "\(name): \(made.tracks)")
            expect((bench.item(id)?.detail?.contains("1 part was missing") == true) == (path == "live.m3u8"), "\(name): \(bench.item(id)?.detail ?? "")")
            if path == "live.mpd" { expect(made.track("soun")?.seconds ?? 0 > 3.5, "Its sound: \(made.tracks)") }
        }
    }
    await section("found by the extractor") { bench in
        let page = URL(string: "https://videos.example/watch/1")!, base = Server.base + "/hls/"
        func pieces(_ track: Int) -> String { "[[\"\(base)dash/init-\(track).m4s\",null],[\"\(base)dash/segment-\(track)-001.m4s\",2],[\"\(base)dash/segment-\(track)-002.m4s\",2]]" }
        MediaExtractor.answers[page] = """
        {"title":"Lesson","entries":[],"cookies":[],"videos":[{"id":"1","title":"Lesson one","author":"Ann","site":"Test","page":"\(page)","duration":4,"thumbnail":"\(Server.base)/picture","live":false,"subtitles":[],"formats":[
        {"id":"v","url":"\(base)dash/init-0.m4s","ext":"mp4","protocol":"http_dash_segments","height":90,"width":160,"vcodec":"avc1.4d400b","acodec":"none","tbr":100,"fragments":\(pieces(0))},
        {"id":"a","url":"\(base)dash/init-1.m4s","ext":"m4a","protocol":"http_dash_segments","vcodec":"none","acodec":"mp4a.40.2","tbr":64,"fragments":\(pieces(1))}]}]}
        """
        let id = bench.center.enqueue(DownloadRequest(url: page, title: "Lesson one", kind: .stream, mediaIntent: true, extracted: true)); try await bench.done(id)
        let made = try movie(bench, id, "extracted"); expect(made.track("vide") != nil && made.track("soun") != nil && made.cover && made.title, "Joined \(made.tracks), cover \(made.cover)")
        expect(bench.item(id)?.source == page, "Remembers its page")
    }
    await section("private streams") { bench in
        try await bench.vault.setup(passcode: "2468"); await bench.center.openPrivate()
        var request = stream(Server.hls("a10/master/master.m3u8", "token=1&rate=100000"), "Hidden"); request.privately = true
        let id = try XCTUnwrap(bench.center.enqueue(request))
        try await bench.until("a piece") { (bench.item(id)?.pieces?.done ?? 0) >= 2 }
        await bench.center.closePrivate(); await bench.vault.lock()
        expect(bench.center.items.isEmpty && bench.leftovers.isEmpty, "Sealed")
        try await bench.vault.unlock(passcode: "2468"); await bench.center.openPrivate()
        // On a quick computer it can be saved just before the lock. Then it is in the library and no longer in the list.
        var saved = bench.item(id) == nil ? try await bench.vault.completedTransferItem(id)?.id : nil
        if saved == nil { try await bench.done(id); if case .vaultItem(let made)? = bench.item(id)?.location { saved = made } }
        guard let saved else { expect(false, "Private stream \(String(describing: bench.item(id)))"); return }
        let reader = try await bench.vault.reader(for: saved), data = try reader.all(limit: 64 << 20); await bench.vault.release(reader)
        expect(try Movie(data).track("vide") != nil, "Private video")
        await bench.center.closePrivate(); await bench.vault.lock()
    }
}

/// The file name of a playlist's last piece.
private func lastPiece(_ folder: String) -> String {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FM_STREAMS"] ?? "Tests/Fixtures/Streams")
    let text = (try? String(contentsOf: root.appendingPathComponent(folder + "/index.m3u8"), encoding: .utf8)) ?? ""
    return text.split(whereSeparator: \.isNewline).last { !$0.hasPrefix("#") }.map(String.init) ?? "none"
}
