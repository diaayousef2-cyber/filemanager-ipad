import Foundation

/// WebM as one MP4, and what a page's player loads, cut and put in order again.
extension MediaChecks {
    static func capture(_ root: URL, seed: UInt64, cases: Int) throws {
        let folder = root.appendingPathComponent("webm")
        func file(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
        try webm(file)
        try segments(file, seed: seed)
        try captured(file, seed: seed)
        try damagedCapture(file, seed: seed, cases: max(400, cases / 5))
        try smooth(root.appendingPathComponent("smooth/film.ism"), seed: seed, cases: max(400, cases / 10))
    }

    /// A Smooth Streaming manifest, whole and damaged.
    private static func smooth(_ folder: URL, seed: UInt64, cases: Int) throws {
        let manifest = try Data(contentsOf: folder.appendingPathComponent("Manifest")), base = URL(string: "https://media.example/film.ism/Manifest")!
        check(SmoothManifest.looksLike(manifest) && BrowserMediaKind.from(prefix: manifest) == .dash && BrowserMediaKind.from(url: base) == .dash, "Smooth is recognized")
        let film = try SmoothManifest.presentation(data: manifest, base: base), options = StreamCatalog.options(film, source: base)
        check(options.video.filter { !$0.audioOnly }.compactMap(\.height).sorted() == [90, 180] && options.drm == nil && abs((options.duration ?? 0) - 6.07) < 0.1, "Choices \(options.video.map(\.id))")
        let first = film.representations.first { $0.height == 180 }.flatMap { film.plan($0.id) }
        check(first?.media.map(\.url.absoluteString).last == "https://media.example/film.ism/QualityLevels(200000)/Fragments(video=40000000)", "Address \(first?.media.last?.url.absoluteString ?? "")")
        let fragment = try Data(contentsOf: folder.appendingPathComponent("QualityLevels(200000)/Fragments(video=0)"))
        let text = String(data: manifest, encoding: .utf16)!, locked = text.replacingOccurrences(of: "</SmoothStreamingMedia>", with: "<Protection><ProtectionHeader/></Protection></SmoothStreamingMedia>")
        check(StreamCatalog.options(try SmoothManifest.presentation(data: Data(locked.utf8.dropFirst(0)), base: base), source: base).drm != nil, "Protected Smooth")
        var random = Random(state: seed ^ 0x5300), read = 0
        for _ in 0..<cases {
            var data = Data(text.utf8)
            for _ in 0...random.next(4) {
                let at = random.next(data.count)
                switch random.next(3) {
                case 0: data[at] = UInt8(random.next(128))
                case 1: data.removeSubrange(at..<min(data.count, at + 1 + random.next(30)))
                default: data.insert(contentsOf: Data(["99999999999999999999", "-1", "184467440737095516", "0", "r=\"900000\" "][random.next(5)].utf8), at: at)
                }
                data = Data(data)
            }
            if let made = try? SmoothManifest.presentation(data: data, base: base) { read += 1; _ = StreamCatalog.options(made, source: base) }
            var piece = fragment.prefix(2_000 + random.next(3_000)); piece[random.next(400)] = UInt8(random.next(256))
            check(SmoothManifest.retrack(Data(piece)).count == piece.count, "Another length after retracking")
        }
        print("SMOOTH_FUZZ cases=\(cases) readable=\(read)")
    }

    private static func web(_ data: Data, _ kinds: Set<MediaTrackKind> = [.video, .audio]) -> MP4Muxer.Input {
        MP4Muxer.Input(kinds: kinds) { WebMSampleSource(DataByteSource(data), kinds: kinds) }
    }
    private static func keep(_ data: Data, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["FM_KEEP_MOVIES"] else { return }
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }
    private static func samples(_ source: MediaSampleSource) throws -> [(time: Double, data: Data, sync: Bool, track: Int)] {
        var result: [(Double, Data, Bool, Int)] = []
        while let sample = try source.next() { result.append((Double(sample.dts) / Double(source.tracks[sample.track].timescale), sample.data, sample.sync, sample.track)) }
        return result
    }

    private static func webm(_ file: (String) throws -> Data) throws {
        for (name, inputs, codec, sounds, frames) in [
            ("vp9 and opus from two files", [web(try file("video.webm"), [.video]), web(try file("sound.webm"), [.audio])], "vp09", ["Opus"], 120),
            ("live, without sizes", [web(try file("live.webm"))], "vp09", ["Opus"], 120),
            ("av1", [web(try file("av1.webm"))], "av01", ["Opus"], 120),
            ("vp8, sound left out", [web(try file("vp8-vorbis.webm"), [.video])], "vp08", [], 120),
            ("quality changes in between", [web(try file("small.webm") + file("video.webm"))], "vp09", [], 240)] as [(String, [MP4Muxer.Input], String, [String], Int)] {
            let muxer = MP4Muxer(inputs: inputs), (movie, summary) = try write(muxer)
            verify(movie, summary, name)
            check(summary.videoCodec == codec && summary.audioCodecs == sounds, "\(name): \(summary.videoCodec ?? "-") \(summary.audioCodecs)")
            let track = try tables(movie).first
            check(track?.sizes.count == frames, "\(name): \(track?.sizes.count ?? 0) pictures")
            if frames == 120 { check(abs(summary.duration - 4) < 0.1, "\(name): \(summary.duration) s") }
            try keep(movie, name + ".mp4")
        }
        let first = try samples(WebMSampleSource(DataByteSource(file("video.webm"))))
        check(first.first?.sync == true && first.filter(\.sync).count == 4, "Key frames: \(first.filter(\.sync).count)")
        let vorbis = MP4Muxer(inputs: [web(try file("vp8-vorbis.webm"))])
        do { _ = try vorbis.prepare(); check(false, "Vorbis went into an MP4") } catch { check((error as? FMError) != nil, "Vorbis: \(error)") }
    }

    private static func pieces(_ data: Data, _ random: inout Random, offset: Double = 0, largest: Int = 40_000) throws -> [MediaSegmenter.Piece] {
        var segmenter = MediaSegmenter(), result: [MediaSegmenter.Piece] = [], at = 0
        while at < data.count {
            let count = min(data.count - at, 1 + random.next(random.next(4) == 0 ? 9 : largest))
            result += try segmenter.append(data.subdata(in: at..<(at + count)), offset: offset); at += count
        }
        return result + (try segmenter.finish(offset: offset))
    }
    private static func bytes(_ pieces: [MediaSegmenter.Piece]) -> Data {
        pieces.reduce(into: Data()) { data, piece in switch piece { case .header(_, let part): data.append(part); case .segment(let part, _, _): data.append(part) } }
    }
    private static func source(_ data: Data, webm: Bool) throws -> MediaSampleSource { webm ? WebMSampleSource(DataByteSource(data)) as MediaSampleSource : FragmentSampleSource(DataByteSource(data)) }

    /// However the player cuts its appends, the same samples come out.
    private static func segments(_ file: (String) throws -> Data, seed: UInt64) throws {
        var random = Random(state: seed)
        for name in ["video.webm", "sound.webm", "live.webm", "av1.webm", "vp9-fragments.mp4", "fragments.mp4"] {
            let data = try file(name), webm = name.hasSuffix("webm")
            let whole = try samples(source(data, webm: webm))
            for round in 0..<12 {
                let offset = round % 3 == 0 ? 0 : Double(random.next(4_000)) / 4, cut = try pieces(data, &random, offset: offset)
                let again = try samples(source(bytes(cut), webm: webm))
                let same = again.count == whole.count && zip(again, whole).allSatisfy { $0.data == $1.data && $0.sync == $1.sync && abs($0.time - $1.time - offset) < 0.002 }
                check(same, "\(name) in pieces, \(offset) s later: \(again.count) of \(whole.count) samples")
                var headers = 0, end = offset, straight = true
                for piece in cut {
                    switch piece {
                    case .header(let info, _): headers += 1; check(info.video ? info.width == 320 && info.height == 180 : info.audio, "\(name): \(info)")
                    case .segment(_, let start, let stop): if abs(start - end) > 0.06 { straight = false }; end = stop
                    }
                }
                check(headers == 1 && straight && abs(end - offset - 4) < 0.1, "\(name): \(headers) headers, until \(end - offset)")
            }
        }
        // Encrypted media is refused at its header.
        var secret = try file("fragments.mp4")
        for place in secret.indices.dropLast(4) where secret[place..<(place + 4)].elementsEqual("avc1".utf8) { secret.replaceSubrange(place..<(place + 4), with: Data("encv".utf8)); break }
        do { _ = try pieces(secret, &random); check(false, "Took encrypted media") } catch { check(error is ProtectedMedia, "Encrypted: \(error)") }
        do { var other = MediaSegmenter(); _ = try other.append(Data([0xFF, 0xF1, 0x50, 0x80, 1, 2, 3, 4, 5, 6])); check(false, "Took plain sound for a container") } catch {}
    }

    /// Out of order, twice, partly in a smaller picture: one straight movie in the end.
    private static func captured(_ file: (String) throws -> Data, seed: UInt64) throws {
        var random = Random(state: seed ^ 0xCA97)
        let large = try pieces(file("video.webm"), &random), small = try pieces(file("small.webm"), &random), sound = try pieces(file("sound.webm"), &random)
        func segments(_ pieces: [MediaSegmenter.Piece]) -> [MediaSegmenter.Piece] { pieces.filter { if case .segment = $0 { return true }; return false } }
        for round in 0..<60 {
            var track = CapturedTrack(), spool = Data()
            func add(_ piece: MediaSegmenter.Piece) {
                let at = track.length
                guard track.add(piece) else { return }
                check(at == Int64(spool.count), "Place \(at) of \(spool.count)")
                spool.append(bytes([piece]))
            }
            var order = segments(large)
            for index in order.indices.reversed() { order.swapAt(index, random.next(index + 1)) }
            let left = round % 4 == 0 ? order.removeLast() : nil
            if round % 2 == 0 { add(small[0]); for piece in segments(small).prefix(2) { add(piece) } }
            add(large[0])
            for piece in order { add(piece); if random.next(2) == 0 { add(piece) } }
            let size = spool.count
            for piece in order { add(piece) }
            check(spool.count == size, "The same pieces were stored twice")
            let gaps = track.gaps(until: 4)
            if case .segment(_, let start, let end)? = left {
                check(round % 2 == 0 || gaps.count == 1 && abs(gaps[0].lowerBound - start) < 0.1 && abs(gaps[0].upperBound - end) < 0.1, "Gap \(gaps) for \(start)-\(end)")
            } else { check(gaps.isEmpty && abs(track.seconds - 4) < 0.1, "Gaps \(gaps), \(track.seconds) s") }
            check(track.info?.height == 180, "Height \(track.info?.height ?? 0)")
            // A stop and a restart in between.
            let kept = try JSONDecoder().decode(CapturedTrack.self, from: JSONEncoder().encode(track))
            let stored = spool
            func read() throws -> MediaByteSource { SliceSource(kept.slices()) { DataByteSource(stored) } }
            let shown = try samples(WebMSampleSource(read()))
            check(zip(shown, shown.dropFirst()).allSatisfy { $0.time < $1.time }, "Times go back")
            if left == nil { check(shown.count == 120, "\(shown.count) pictures of 120") }
            let tones = try file("sound.webm")
            let muxer = MP4Muxer(inputs: [MP4Muxer.Input(kinds: [.video]) { WebMSampleSource(try read()) }, web(tones, [.audio])]), (movie, summary) = try write(muxer)
            verify(movie, summary, "captured \(round)")
            if round == 2 || round == 3 { try keep(movie, "captured \(round).mp4") }
        }
        check(sound.count > 1, "Sound in pieces")
    }

    private static func damagedCapture(_ file: (String) throws -> Data, seed: UInt64, cases: Int) throws {
        var random = Random(state: seed ^ 0xDA3A)
        let inputs = try ["video.webm", "sound.webm", "live.webm", "av1.webm", "vp9-fragments.mp4", "fragments.mp4"].map { ($0, try file($0)) }
        var read = 0
        for _ in 0..<cases {
            var (name, data) = inputs[random.next(inputs.count)]
            if random.next(3) == 0 { data = data.prefix(min(data.count, 2_000 + random.next(40_000))) }
            for _ in 0..<random.next(4) {
                let at = random.next(random.next(2) == 0 ? min(600, data.count) : data.count)
                switch random.next(3) {
                case 0: data[at] = UInt8(random.next(256))
                case 1: data.removeSubrange(at..<min(data.count, at + 1 + random.next(12)))
                default: data.insert(contentsOf: (0..<random.next(9)).map { _ in UInt8(random.next(256)) }, at: at)
                }
                data = Data(data)
            }
            let webm = name.hasSuffix("webm")
            if let list = try? samples(source(data, webm: webm)) { read += 1; check(list.allSatisfy { $0.time.isFinite }, "A time without end") }
            var track = CapturedTrack(), spool = Data()
            if let cut = try? pieces(data, &random) {
                for piece in cut where track.add(piece) { spool.append(bytes([piece])) }
                check(Int64(spool.count) == track.length && track.slices().allSatisfy { $0.offset >= 0 && $0.offset + Int64($0.length) <= track.length }, "Slices outside the spool")
                let stored = spool, slices = track.slices()
                let muxer = MP4Muxer(inputs: [MP4Muxer.Input {
                    let bytes = SliceSource(slices) { DataByteSource(stored) }
                    return webm ? WebMSampleSource(bytes) as MediaSampleSource : FragmentSampleSource(bytes)
                }])
                if let (movie, summary) = try? write(muxer) { verify(movie, summary, "damaged \(name)") }
            }
        }
        print("CAPTURE_FUZZ cases=\(cases) readable=\(read)")
    }
}
