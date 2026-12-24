// Host checks for the media core: the loopback HTTP request parser (path traversal, ranges,
// header limits), subtitle parsing (round trip and differential lookup), the editor's time
// mapping, A–B loops, tap accumulation, resume positions and smart playlist rules.
import Foundation
import Core

enum PlaybackChecks {
    static func run(seed: UInt64, cases: Int) {
        var native = VLCRepeatClock()
        native.reset(seconds: 1.82, at: 10)
        check(native.accept(0.15, at: 10.03, rate: 1, end: 2, mayWrap: true) == nil, "early rewind rejected")
        check(native.accept(0.15, at: 10.22, rate: 1, end: 2, mayWrap: true) == 0.15, "native repeat accepts delayed first report")
        check(native.accept(0.25, at: 10.32, rate: 1, end: 2, mayWrap: true) == 0.25, "new native pass advances")
        clockAndTurnFuzz(seed: seed, cases: cases)
        PlayerEngineChecks.run(seed: seed, cases: cases)
        loopbackExamples()
        loopbackFuzz(seed: seed, cases: cases)
        rangeDifferential(seed: seed &+ 1, cases: cases)
        subtitleExamples()
        subtitleRoundTrip(seed: seed &+ 2, cases: max(500, cases / 50))
        subtitleFuzz(seed: seed &+ 3, cases: max(2_000, cases / 10))
        policyChecks(seed: seed &+ 4, cases: cases)
        resumeChecks(seed: seed &+ 5, cases: max(2_000, cases / 10))
        smartChecks(seed: seed &+ 6, cases: max(1_000, cases / 20))
    }

    static func clockAndTurnFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            let a = Double(random.int(0...900_000)) / 600
            let duration = Double(random.int(120...2400)) / 600
            let rate = [0.1, 0.25, 0.5, 1, 1.5, 2, 4][random.int(0...6)]
            let fps = [12.0, 23.976, 30.0, 60.0, 120.0][random.int(0...4)]
            let margin = LoopTiming.endMargin(length: duration, fps: fps, rate: rate)
            check(margin > 0 && margin <= 0.025 && margin * rate * fps <= 0.5001 && margin * rate <= duration * 0.05 + 1e-9,
                  "a file's last picture keeps at least half its time")
            let cost = Double(random.int(20...1500)) / 1000, waiting = LoopTiming.waiting(length: duration, rate: rate, cost: cost)
            check((1...4).contains(waiting) && (waiting == 4 || Double(waiting) * duration / rate >= cost), "enough players wait for the next turn \(waiting)")
            let advance = LoopTiming.preroll(length: duration, rate: rate, fps: fps) * rate
            check(advance * fps <= 0.751, "a prepared video keeps its first frame")
            let wake = Double(random.int(0...200)) / 1000
            let warm = LoopTiming.preroll(length: duration, rate: rate, fps: fps, restart: wake)
            check(warm <= duration / rate * 0.25 && warm >= min(wake, duration / rate * 0.25)
                  && (warm - wake) * rate * fps <= 0.5001, "restart compensation is bounded")
            let slow = LoopTiming.preroll(length: duration, rate: rate, fps: fps, restart: 0.7)
            check(slow <= duration / rate * 0.8 + 1e-9 && slow >= min(0.7, duration / rate * 0.8) - 1e-9, "a slow start is allowed for")
            let b = a + duration
            let tail = min(duration / rate, 0.45)
            let due = LoopTiming.turnDelay(end: b, reported: b - tail * rate, age: 0,
                                           rate: rate, length: duration, fps: fps) ?? -1
            check(due >= 0 && due <= tail && (tail - due + advance / rate) * fps * rate <= 1.0001,
                  "video handoff stays within one frame at every speed")
            guard let line = LoopTimeline(start: a, end: a + duration, lead: a) else {
                check(false, "valid tick span"); continue
            }
            let pass = random.int(1...line.repeats)
            let cut = (duration * 600 * Double(pass)).rounded() / 600
            check(abs(line.media(at: cut) - a) < 1e-8 && line.pass(at: cut) == pass, "exact CMTime cut returns to A")
            check(abs(line.media(at: cut - 1.0 / 600) - (line.end - 1.0 / 600)) < 1e-8, "last tick stays before B")
            let left = duration / rate
            let delay = LoopTiming.turnDelay(end: a + duration, reported: a, age: 0, rate: rate, length: duration) ?? -1
            check(delay >= left * 0.95 - 1e-9 && delay <= left, "a loop keeps its playing time, however far its end is")
        }
        if let fractional = LoopTimeline(start: 1.2, end: 3.1, lead: 2.8) {
            check(fractional.leadIn == 0.3 && fractional.media(at: 0.3) == 1.2 && fractional.pass(at: 0.3) == 1,
                  "fractional lead-in and first cut agree")
        } else { check(false, "fractional lead-in") }
        for hz in [44_100.0, 48_000.0, 90_000.0, 60_000.0] {
            let a = 123_457 / hz, b = 181_927 / hz
            guard let line = LoopTimeline(start: a, end: b, lead: a) else { check(false, "sample-accurate loop"); return }
            check(line.start == a && line.end == b, "edges preserve individual samples")
            let tick = 1.0 / Double(LoopTimeline.timescale)
            check(line.media(at: line.total) == a && abs(line.media(at: line.total - tick) - (b - tick)) < 1e-10, "last tick and wrap")
        }
        check(LoopTiming.projected(seconds: 3, age: .infinity, rate: 1, end: 10) == 3, "invalid report age")
        // How long a player takes to get going: a big miss counts at once, a small one slowly, nonsense never.
        check(LoopTiming.restart(0.045, measured: 0.7) == 0.7 && LoopTiming.restart(0.045, measured: 3) == 0.045 && LoopTiming.restart(0.045, measured: .nan) == 0.045
              && abs(LoopTiming.restart(0.04, measured: 0.08) - 0.05) < 1e-9 && LoopTiming.restart(0.04, measured: -0.1) == 0.03, "learnt restart delay")
        check(LoopTimeline(start: 0, end: .greatestFiniteMagnitude) == nil, "unsafe CMTime")
        print("Playback clock and loop boundaries: \(cases) seeded cases")
    }

    static let token = "AbCdEfGhIjKlMnOpQrStUv01"

    static func request(_ target: String, method: String = "GET", headers: [String] = [], version: String = "HTTP/1.1") -> [UInt8] {
        Array(([method + " " + target + " " + version] + headers + ["", ""]).joined(separator: "\r\n").utf8)
    }

    static func parsed(_ bytes: [UInt8]) -> LoopbackHTTP.Request? {
        if case let .request(request, consumed) = LoopbackHTTP.parse(bytes) { check(consumed <= bytes.count, "consumed within input"); return request }
        return nil
    }

    // MARK: Loopback HTTP

    static func loopbackExamples() {
        let base = "/" + token + "/"
        let simple = parsed(request(base + "Play.m3u8", headers: ["Host: 127.0.0.1:5000"]))
        check(simple?.path == ["Play.m3u8"] && simple?.method == .get && simple?.keepAlive == true, "plain GET")
        check(parsed(request(base + "video/seg%20001.ts?x=1#f", method: "HEAD"))?.path == ["video", "seg 001.ts"], "HEAD, encoded space, query ignored")
        check(parsed(request(base + "a.ts", headers: ["Connection: close"]))?.keepAlive == false, "close")
        check(parsed(request(base + "a.ts", version: "HTTP/1.0"))?.keepAlive == false, "1.0 closes by default")
        check(parsed(request(base + "a.ts", headers: ["Connection: keep-alive"], version: "HTTP/1.0"))?.keepAlive == true, "1.0 keep-alive")
        check(parsed(request(base + "%D9%85%D8%B1%D8%AD%D8%A8%D8%A7.ts"))?.path == ["مرحبا.ts"], "UTF-8 names")
        for evil in ["..", ".", "%2e%2e", "%2E%2e", "a%2Fb", "a%5Cb", "a%00b", "%", "%2", "%zz", "", "%C0%AF", "%FF", "a/../b", "./a"] {
            check(parsed(request(base + evil)) == nil, "refused target component: \(evil)")
        }
        for target in ["*", "http://127.0.0.1/" + token + "/a", "/short/a", "/" + token, "/" + token + "/", "/" + token + "/a//b", "/" + token + "!/a", "/tok%20en0123456789abcdef/a"] {
            check(parsed(request(target)) == nil, "refused target: \(target)")
        }
        check(LoopbackHTTP.parse(request(base + "a", method: "POST")) == .failure(405), "POST refused with 405")
        check(LoopbackHTTP.parse(request(base + "a", version: "HTTP/2.0")) == .failure(505), "HTTP/2 refused")
        check(LoopbackHTTP.parse(request(base + "a", headers: ["Transfer-Encoding: chunked"])) == .failure(400), "no request bodies")
        check(LoopbackHTTP.parse(request(base + "a", headers: ["Content-Length: 5"])) == .failure(400), "no request bodies")
        check(LoopbackHTTP.parse(request(base + "a", headers: ["Range: bytes=0-1", "Range: bytes=2-3"])) == .failure(400), "one Range only")
        check(LoopbackHTTP.parse(request(base + "a", headers: [" folded: x"])) == .failure(400), "no folded headers")
        check(LoopbackHTTP.parse(request(base + "a", headers: ["Bad Header: x"])) == .failure(400), "header names are tokens")
        check(LoopbackHTTP.parse(Array("GET / HTTP/1.1\r\nHost: x".utf8)) == .incomplete, "incomplete header waits")
        check(LoopbackHTTP.parse([UInt8](repeating: 65, count: LoopbackHTTP.headerLimit + 10)) == .failure(431), "endless header refused")
        check(LoopbackHTTP.parse(request(base + "a", headers: (0..<70).map { "X-\($0): y" })) == .failure(431), "too many headers")
        check(LoopbackHTTP.parse(request(base + "a", headers: ["X: \u{00e9}"])) == .failure(400), "non-ASCII header bytes")
        // Two pipelined requests: the first consumes exactly its own bytes.
        let first = request(base + "one.ts"), both = first + request(base + "two.ts")
        if case let .request(one, consumed) = LoopbackHTTP.parse(both) {
            check(one.path == ["one.ts"] && consumed == first.count, "pipelined first request")
            check(parsed(Array(both[consumed...]))?.path == ["two.ts"], "pipelined second request")
        } else { check(false, "pipelined parse") }
        // Ranges.
        check(LoopbackHTTP.range("bytes=0-99") == .from(0, through: 99), "closed range")
        check(LoopbackHTTP.range("bytes=100-") == .from(100, through: nil), "open range")
        check(LoopbackHTTP.range("bytes=-500") == .suffix(500), "suffix")
        for bad in ["bytes=", "bytes=-", "bytes=5-1", "bytes=a-b", "bytes=1-2,3-4", "items=0-1", "bytes=-0", "bytes=+1-2", "bytes=99999999999999999999999-"] {
            check(LoopbackHTTP.range(bad) == nil, "ignored range: \(bad)")
        }
        check(LoopbackHTTP.slice(.from(5, through: 100), size: 10) == .partial(5, 9), "clamped end")
        check(LoopbackHTTP.slice(.from(10, through: nil), size: 10) == .unsatisfiable, "start at size")
        check(LoopbackHTTP.slice(.suffix(50), size: 10) == .partial(0, 9), "suffix longer than file")
        check(LoopbackHTTP.slice(.suffix(1), size: 0) == .unsatisfiable, "empty file")
        check(LoopbackHTTP.tokenMatches(token, token) && !LoopbackHTTP.tokenMatches(token, token + "x") && !LoopbackHTTP.tokenMatches("", token), "token comparison")
        let header = String(decoding: LoopbackHTTP.responseHeader(status: 206, contentType: "video/mp2t", length: 10, slice: .partial(5, 14), total: 100, keepAlive: true), as: UTF8.self)
        check(header.hasPrefix("HTTP/1.1 206 Partial Content\r\n") && header.contains("Content-Range: bytes 5-14/100\r\n") && header.hasSuffix("\r\n\r\n"), "206 header")
        check(LoopbackHTTP.contentType(for: "Play.M3U8") == "application/vnd.apple.mpegurl" && LoopbackHTTP.contentType(for: "x.m4s") == "video/mp4", "content types")
    }

    static func loopbackFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let pieces = ["GET", "HEAD", "PUT", " ", "/", token, "%", "%2e", "%2F", "%00", "%41", "..", ".", "a", "ü", "\r\n", "\r\n\r\n", "\n", ":", "Range: bytes=", "Connection: close",
                      "Host: x", "HTTP/1.1", "HTTP/1.0", "?", "#", "-", "0", "99", "\t", "\u{0}", "Transfer-Encoding: x", "\\"]
        var accepted = 0
        for _ in 0..<cases {
            var bytes: [UInt8]
            if random.chance(50) {
                // A valid request with one mutation.
                var text = "GET /" + token + "/" + random.pick(["a.ts", "v/b.m4s", "%41.ts", "x%20y.ts"]) + " HTTP/1.1\r\nHost: h\r\nRange: bytes=\(random.int(0...50))-\(random.int(0...60))\r\n\r\n"
                var scalars = Array(text.unicodeScalars)
                for _ in 0..<random.int(0...3) where !scalars.isEmpty {
                    let index = random.int(0...scalars.count - 1)
                    switch random.int(0...2) {
                    case 0: scalars.remove(at: index)
                    case 1: scalars.insert(random.pick(Array("/.%\0\r\n: -aZ\\é".unicodeScalars)), at: index)
                    default: scalars[index] = random.pick(Array("/.%\0\r\n: -aZ\\".unicodeScalars))
                    }
                }
                text = String(String.UnicodeScalarView(scalars)); bytes = Array(text.utf8)
            } else if random.chance(30) {
                bytes = (0..<random.int(0...400)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            } else {
                bytes = Array((0..<random.int(1...24)).map { _ in random.pick(pieces) }.joined().utf8)
            }
            switch LoopbackHTTP.parse(bytes) {
            case .incomplete: check(!bytes.contains(13) || LoopbackHTTP.parse(bytes + Array("\r\n\r\n".utf8)) != .incomplete || bytes.count > LoopbackHTTP.headerLimit, "incomplete resolves once the header ends")
            case let .failure(status): check([400, 404, 405, 431, 505].contains(status), "failure status \(status)")
            case let .request(request, consumed):
                accepted += 1
                check(consumed <= bytes.count && consumed >= 4, "consumed bounds")
                // The parser only checks the token's shape; the server compares its value.
                check((16...128).contains(request.token.utf8.count) && request.token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }, "token shape: \(request.token)")
                check(LoopbackHTTP.tokenMatches(request.token, token) == (request.token == token), "token comparison agrees with equality")
                check(!request.path.isEmpty && request.path.count <= LoopbackHTTP.depthLimit, "path depth")
                for component in request.path {
                    check(component != "." && component != ".." && !component.contains("/") && !component.contains("\\") && !component.contains("\u{0}") && valid(component), "safe component: \(component.debugDescription)")
                }
            }
        }
        print("PLAYBACK_LOOPBACK_FUZZ cases=\(cases) accepted=\(accepted)")
        // Encoding any valid name the way the app builds URLs decodes back to the same name.
        var names = 0
        for _ in 0..<cases / 5 {
            let name = String((0..<random.int(1...20)).map { _ in random.pick(Array("aZ09 .-_~%+&?#éمر😀[]".unicodeScalars)).description }.joined())
            guard valid(name) else { continue }
            names += 1
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127))).union(CharacterSet(charactersIn: "-._~"))) ?? ""
            check(parsed(request("/" + token + "/" + encoded))?.path == [name], "name round trip: \(name.debugDescription)")
        }
        print("PLAYBACK_NAME_ROUNDTRIP names=\(names)")
    }

    static func rangeDifferential(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            let size = UInt64(random.int(0...5_000)), a = UInt64(random.int(0...6_000)), b = UInt64(random.int(0...6_000))
            let kind = random.int(0...2)
            let range: LoopbackHTTP.ByteRange = kind == 0 ? .from(a, through: b >= a ? b : nil) : (kind == 1 ? .from(a, through: nil) : .suffix(max(1, b)))
            let slice = LoopbackHTTP.slice(range, size: size)
            // Reference: the bytes a client asked for that exist.
            var expected: (UInt64, UInt64)?
            switch range {
            case let .from(start, through): if start < size { expected = (start, min(through ?? size - 1, size - 1)) }
            case let .suffix(count): if size > 0 { expected = (size - min(count, size), size - 1) }
            }
            if let (first, last) = expected { check(slice == .partial(first, last) && first <= last && last < size, "slice \(range) of \(size)") }
            else { check(slice == .unsatisfiable, "unsatisfiable \(range) of \(size)") }
            // Text form agrees with the structured form.
            let text: String
            switch range { case let .from(start, through): text = "bytes=\(start)-" + (through.map(String.init) ?? ""); case let .suffix(count): text = "bytes=-\(count)" }
            check(LoopbackHTTP.range(text) == range, "range text \(text)")
        }
    }

    // MARK: Subtitles

    static func subtitleExamples() {
        let srt = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i> {\\an8}there\r\n\r\n2\r\n00:00:02,000 --> 00:00:03,000 X1:0\r\nOverlap &amp; more\r\n\r\n3\r\n00:00:04,000 --> 00:00:03,000\r\nBackwards\r\n"
        let track = try? SubtitleTrack.parse(srt)
        check(track?.cues.count == 2, "SRT cues: \(track?.cues.count ?? -1)")
        check(track?.text(at: 1.5) == "Hello there", "SRT tags removed")
        check(track?.text(at: 2.2) == "Hello there\nOverlap & more", "overlap in start order")
        check(track?.text(at: 3.5) == nil && track?.text(at: 0.5) == nil, "gaps")
        check(track?.nextStart(after: 1) == 2, "next cue")
        let vtt = "WEBVTT - title\n\nNOTE a comment\n--> not a cue\n\nSTYLE\n::cue { color: red }\n\ncue-1\n00:01.000 --> 00:02.000 align:start position:10%\n<v Roger>Hi <c.loud>you</c>\n\n01:00:00.500 --> 01:00:01.000\nLate\n"
        let webvtt = try? SubtitleTrack.parse(vtt)
        check(webvtt?.cues.map(\.text) == ["Hi you", "Late"], "VTT: \(webvtt?.cues.map(\.text) ?? [])")
        check(webvtt?.cues.last?.start == 3600.5, "VTT hours")
        let ass = "[Script Info]\nTitle: x\n\n[V4+ Styles]\nFormat: Name\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.50,0:00:03.00,Default,,0,0,0,,{\\b1}Bold,{\\i1} with, commas\\Nnext\\hline\nComment: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,hidden\n"
        let substation = try? SubtitleTrack.parse(ass)
        check(substation?.cues.count == 1 && substation?.cues.first?.text == "Bold, with, commas\nnext line" && substation?.cues.first?.start == 1.5, "ASS: \(substation?.cues.first?.text ?? "nil")")
        check((try? SubtitleTrack.parse(String(repeating: "x", count: SubtitleTrack.inputLimit + 1))) == nil, "size limit")
        check(SubtitleFormat.from(extension: "SSA") == .ass && SubtitleFormat.from(extension: "txt") == nil, "formats")
    }

    static func timestamp(_ value: Double, vtt: Bool) -> String {
        let millis = Int((value * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", millis / 3_600_000, millis / 60_000 % 60, millis / 1000 % 60, vtt ? "." : ",", millis % 1000)
    }

    static func subtitleRoundTrip(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let words = ["hello", "مرحبا", "日本", "a<b", "x & y", "ok", "émoji 😀", "line"]
        for _ in 0..<cases {
            let vtt = random.chance(40)
            var cues: [SubtitleCue] = []
            var time = Double(random.int(0...10_000)) / 1000
            for _ in 0..<random.int(1...30) {
                let start = time, end = start + Double(random.int(1...6_000)) / 1000
                let text = (0..<random.int(1...3)).map { _ in (0..<random.int(1...4)).map { _ in random.pick(words) }.joined(separator: " ") }.joined(separator: "\n")
                cues.append(SubtitleCue(start: start, end: end, text: text))
                time = start + Double(random.int(0...4_000)) / 1000
            }
            var document = vtt ? "WEBVTT\n\n" : ""
            for (index, cue) in cues.enumerated() {
                let escaped = vtt ? cue.text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") : cue.text.replacingOccurrences(of: "<", with: "")
                document += (vtt ? "" : "\(index + 1)\n") + timestamp(cue.start, vtt: vtt) + " --> " + timestamp(cue.end, vtt: vtt) + "\n" + escaped + "\n\n"
            }
            guard let track = try? SubtitleTrack.parse(random.chance(30) ? document.replacingOccurrences(of: "\n", with: "\r\n") : document) else { check(false, "round trip parse"); continue }
            let expected = cues.map { cue -> SubtitleCue in var cue = cue; if !vtt { cue.text = cue.text.replacingOccurrences(of: "<", with: "") }; return cue }
                .enumerated().sorted { $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start }.map(\.element)
            check(track.cues.count == expected.count, "round trip count \(track.cues.count) vs \(expected.count)")
            for (got, want) in zip(track.cues, expected) {
                check(abs(got.start - want.start) < 0.0011 && abs(got.end - want.end) < 0.0011 && got.text == want.text, "round trip cue \(want.text.debugDescription) → \(got.text.debugDescription)")
            }
            // Lookup agrees with a brute-force reference.
            for _ in 0..<20 {
                let at = Double(random.int(0...60_000)) / 1000
                let reference = track.cues.filter { $0.start <= at && $0.end > at }.map(\.text)
                check(track.text(at: at) == (reference.isEmpty ? nil : reference.joined(separator: "\n")), "lookup at \(at)")
            }
        }
    }

    static func subtitleFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let pieces = ["00:00:01,000", " --> ", "00:00:02.500", "\n", "\r\n", "\n\n", "1", "WEBVTT", "NOTE", "[Events]", "Format: Start, End, Text", "Dialogue: ", ",", "{", "}", "<", ">", "\\N",
                      "0:00:01.00", "99:59:59,999", "&amp;", "&", "--> -->", "text", "مرحبا", "\u{FEFF}", ":", ".", "-1", "60", "1e9"]
        var cues = 0
        let valid = ["1\n00:00:01,000 --> 00:00:02,500\nHello <i>there</i>\n\n2\n00:00:03,000 --> 00:00:04,000\nAgain\n",
                     "WEBVTT\n\n00:01.000 --> 00:02.000 line:0\n<v A>Hi</v>\n\nNOTE x\n\n00:03.000 --> 00:04.000\nBye\n",
                     "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,,{\\i1}Hi\\Nthere\n"]
        for _ in 0..<cases {
            var text = (0..<random.int(0...80)).map { _ in random.pick(pieces) }.joined()
            if random.chance(60) {
                // A real document with a few mutations.
                var scalars = Array(random.pick(valid).unicodeScalars)
                for _ in 0..<random.int(0...6) where !scalars.isEmpty {
                    let index = random.int(0...scalars.count - 1)
                    switch random.int(0...2) {
                    case 0: scalars.remove(at: index)
                    case 1: scalars.insert(random.pick(Array("0123456789:,.-> \n{}<>\\Né".unicodeScalars)), at: index)
                    default: scalars[index] = random.pick(Array("0123456789:,.-> \n{}<>\\".unicodeScalars))
                    }
                }
                text = String(String.UnicodeScalarView(scalars))
            }
            let format: SubtitleFormat? = random.chance(25) ? random.pick(SubtitleFormat.allCases) : nil
            guard let track = try? SubtitleTrack.parse(text, format: format) else { check(false, "parse never throws below the limit"); continue }
            cues += track.cues.count
            var previous = -Double.infinity
            for cue in track.cues {
                check(cue.start.isFinite && cue.end > cue.start && cue.start >= 0 && cue.start >= previous && !cue.text.isEmpty && cue.text.count <= SubtitleTrack.textLimit, "cue invariants")
                previous = cue.start
            }
            _ = track.text(at: Double(random.int(-10...100_000)) / 7)
        }
        print("PLAYBACK_SUBTITLE_FUZZ cases=\(cases) cues=\(cues)")
    }

    // MARK: Policies

    static func policyChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            // Edit time mapping.
            let duration = Double(random.int(1...100_000)) / 100
            var edits = VideoEdits()
            edits.trimStart = Double(random.int(0...Int(duration * 90))) / 100
            edits.trimEnd = random.chance(20) ? 0 : min(duration, edits.trimStart + Double(random.int(1...Int(duration * 100))) / 100)
            edits.speed = random.pick([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2])
            if let map = EditTimeMap(edits: edits, duration: duration) {
                let span = edits.end(duration: duration) - edits.trimStart
                check(abs(map.duration - span / edits.speed) < 1e-9, "edited duration")
                let source = Double(random.int(-1000...Int(duration * 110))) / 100
                let edited = map.edited(fromSource: source)
                check(edited >= 0 && edited <= map.duration, "edited bounds")
                let back = map.source(fromEdited: edited)
                check(abs(back - min(max(source, map.start), map.end)) < 1e-6, "round trip \(source) → \(edited) → \(back)")
                check(map.source(fromEdited: .nan) == map.start && map.edited(fromSource: .infinity) == 0, "non-finite input")
            } else { check(edits.trimEnd != 0 && edits.trimEnd <= edits.trimStart || edits.trimStart >= duration, "only invalid edits have no map") }
            // A–B loop.
            let length = Double(random.int(1...10_000)) / 10
            var loop: ABLoop?
            for _ in 0..<random.int(1...5) {
                let at = Double(random.int(-100...Int(length * 12))) / 10
                let before = loop
                loop = ABLoop.next(loop, at: at, duration: length)
                if before == nil { check(loop?.end == nil && (0...length).contains(loop?.start ?? -1), "A set") }
                else if before?.end != nil { check(loop == nil, "third action clears") }
                if let loop, let end = loop.end {
                    check(end - loop.start >= ABLoop.minimumLength && loop.start >= 0 && end <= length, "loop ordered")
                    loopTimingChecks(start: loop.start, end: end, length: length, random: &random)
                }
            }
            // Swipe seek stays inside the media.
            let rate = SwipeSeek.rate(height: Double(random.int(-100...200)) / 100)
            check(rate >= 0.03 && rate <= 1, "swipe rate bounds")
            let target = SwipeSeek.moved(Double(random.int(-100...10_000)), by: Double(random.int(-5_000...5_000)), width: Double(random.int(0...3_000)), duration: length, rate: rate)
            check(target >= 0 && target <= max(0, length), "swipe bounds")
        }
        check(VideoTapZone.at(0.15) == .leading && VideoTapZone.at(0.15.nextUp) == .center, "left 15 percent")
        check(VideoTapZone.at(0.85.nextDown) == .center && VideoTapZone.at(0.85) == .trailing, "right 15 percent")
        check(VideoTapZone.at(.nan) == .center && VideoTapZone.at(0.50) == .center, "center toggles play")
        var customized = TapSeekAccumulator()
        check(customized.tap(direction: 1, at: 0, seconds: 7) == 7 &&
              customized.tap(direction: 1, at: 0.2, seconds: 7) == 7 && customized.total == 14, "custom gesture step")
        check(customized.tap(direction: -1, at: 1, seconds: .max) == -60 &&
              customized.tap(direction: -1, at: 2, seconds: .min) == -1, "bound corrupted preferences")
        var taps = TapSeekAccumulator()
        check(taps.tap(direction: 1, at: 0) == 10 && taps.total == 10, "first tap")
        check(taps.tap(direction: 1, at: 0.5) == 10 && taps.total == 20, "taps add up")
        check(taps.tap(direction: -1, at: 0.7) == -10 && taps.total == -10, "direction change restarts")
        check(taps.tap(direction: -1, at: 2) == -10 && taps.total == -10, "a pause restarts")
        check(taps.active(at: 2.5) && !taps.active(at: 3), "window")
        check(SwipeSeek.span(duration: 60) == 60 && SwipeSeek.span(duration: 7200) == 600 && SwipeSeek.span(duration: 600) == 90, "swipe span")
        check(SwipeSeek.rate(height: 0.1) == 1 && SwipeSeek.rate(height: 1) == 0.03 && SwipeSeek.rate(height: 0.6) < SwipeSeek.rate(height: 0.4), "higher swipes seek slower")
        check(SwipeSeek.moved(30, by: 100, width: 1000, duration: 7200, rate: 0.5) == 60 && SwipeSeek.moved(10, by: -1000, width: 1000, duration: 60, rate: 1) == 0, "swipe moves the target")
        check(SwipeSeek.moved(10, by: .nan, width: 1000, duration: 60, rate: 1) == 10 && SwipeSeek.moved(.nan, by: 1, width: 1, duration: 60, rate: 1) == 0, "swipe ignores bad input")
    }

    /// The same timeline with a way back: neighbours meet at every turn, up and down, and seeks go forward.
    static func backAndForthChecks(start: Double, end: Double, lead: Double, quick: Bool, random: inout Random) {
        let frame = (end - start) / Double(random.int(3...60))
        guard let line = LoopTimeline(start: start, end: end, lead: lead, back: (start + frame)...(end - frame), quick: quick), line.back != nil else {
            check(end - start < ABLoop.minimumLength || frame * 2 >= end - start, "a way back inside the loop"); return
        }
        let near = LoopTimeline.inside + 1e-6
        let time = Double(random.int(0...Int(min(line.total, 1e6) * 10))) / 10, media = line.media(at: time)
        check(media >= min(line.start, line.lead) - 1e-9 && media <= line.end + 1e-9, "inside the loop's reach")
        let around = line.segment(at: min(time, line.total)), middle = (around.lowerBound + around.upperBound) / 2
        let step = (around.upperBound - around.lowerBound) / 8, back = line.goesBack(at: middle)
        check(abs(line.media(at: middle + step) - line.media(at: middle) - (back ? -step : step)) < near, "a stretch runs one way")
        check(back == (line.pass(at: middle) % 2 == 1), "ways back and passes in turn")
        if around.upperBound < line.total - 1e-6 {
            let after = line.media(at: around.upperBound + 1e-6), before = line.media(at: around.upperBound - 1e-6)
            check(abs(after - before) <= frame + near, "one picture on at a turn \(before) \(after)")
        }
        if let place = line.time(of: start + (end - start) * 0.4) {
            check(!line.goesBack(at: place) && abs(line.media(at: place) - (start + (end - start) * 0.4)) < 1e-6, "a seek lands on a way forward")
        } else { check(false, "every place in the loop can be shown") }
    }

    /// The loop rules both decoders share: seeks inside an A–B loop, the timed turn, the waiting copy.
    static func loopTimingChecks(start: Double, end: Double, length: Double, random: inout Random) {
        let time = Double(random.int(-100...Int(length * 12))) / 10
        let full = random.int(0...1) == 0
        let landed = LoopTiming.target(time, start: start, end: end, full: full)
        if full { check(landed == (time >= end - LoopTiming.endSnap ? start : time), "a seek to a repeating item's end starts it over") }
        else if time <= end { check(landed == time, "a seek inside (or before) the loop lands as asked") }
        else { check(landed == start, "a seek past B lands at A") }
        // Apple's loop timeline: the lead-in is the media from where the copy begins, every pass
        // maps into the loop, passes follow on without drift, and every place it can show maps back.
        let lead = [0, start, Double(random.int(0...Int(end * 10))) / 10, end][random.int(0...3)]
        let quick = random.int(0...1) == 0
        if let line = LoopTimeline(start: start, end: end, lead: lead, quick: quick) {
            let span = quick ? LoopTimeline.quickSpan : LoopTimeline.span, most = quick ? LoopTimeline.quickRepeats : LoopTimeline.maxRepeats
            check(line.repeats >= 2 && line.repeats <= most && (line.total - line.leadIn >= span - 1e-6 || line.repeats == most || line.repeats == 2), "timeline long enough and short to open")
            check(abs(line.start - start) <= 1.0 / 1200 + 1e-9 && abs(line.end - end) <= 1.0 / 1200 + 1e-9, "edges on the grid")
            check(line.lead >= 0 && line.lead < line.end && line.leadIn > 0, "a copy begins before the loop's end")
            if lead >= end { check(line.lead == line.start, "a copy taking over at B begins with a pass") }
            let at = Double(random.int(0...Int(min(line.total, 1e6) * 10))) / 10
            let media = line.media(at: at)
            check(media >= 0 && media <= line.end + 1e-9, "media inside the loop's reach")
            if at < line.leadIn { check(abs(media - (line.lead + at)) < 1e-9, "the lead-in is the media") } else { check(media >= line.start - 1e-9, "passes stay in the loop") }
            check(line.media(at: 0) == line.lead, "a copy begins at its lead")
            let pass = line.pass(at: at)
            check(pass >= 0 && pass <= line.repeats, "pass count")
            if at >= line.leadIn, at < line.total - 1 {
                // One pass later is the same place in the media.
                let next = line.media(at: at + line.length)
                check(abs(next - media) < 1e-6 || abs(abs(next - media) - line.length) < 1e-6, "passes line up \(media) \(next)")
                let nextPass = line.pass(at: at + line.length)
                check(nextPass >= pass && nextPass <= min(line.repeats, pass + 2), "passes go up one at a time")
            }
            check(line.media(at: line.leadIn) == line.start, "the loop's end is its start")
            // The stretch without a cut around a time holds it and begins at the lead or at A.
            let around = line.segment(at: min(at, line.total))
            check(around.contains(min(at, line.total)) || at >= line.total, "the stretch holds the time \(at)")
            check(around.upperBound - around.lowerBound <= max(line.leadIn, line.length) + 1e-9, "a stretch is one pass or the lead-in")
            let first = line.media(at: around.lowerBound)
            // (At a turn, rounding may give B a hair early: in a loop that is the same moment as A.)
            check(abs(first - line.lead) < 1e-6 || abs(first - line.start) < 1e-6 || abs(first - line.end) < 1e-6, "a stretch begins at the lead or at A")
            // A place in the media maps to a time of the copy and back.
            let place = Double(random.int(-10...Int(line.end * 10 + 10))) / 10
            if let time = line.time(of: place) {
                check(time >= 0 && time < line.total && abs(line.media(at: time) - place) < 1e-6, "a place maps there and back \(place)")
            } else { check(place >= line.end || place < min(line.lead, line.start), "only places the copy cannot show have no time") }
        }
        backAndForthChecks(start: start, end: end, lead: lead, quick: quick, random: &random)
        check(LoopTiming.target(.nan, start: start, end: end, full: full) == start, "a bad seek lands at A")
        // The turn: never negative, sooner for later reports and faster rates.
        let reported = Double(random.int(0...Int(end * 100))) / 100
        let age = Double(random.int(0...40)) / 100
        let rate = [0.25, 0.5, 1, 1.5, 2, 3][random.int(0...5)]
        if let delay = LoopTiming.turnDelay(end: end, reported: reported, age: age, rate: rate) {
            check(abs(delay - max(0, (end - reported) / rate - age - LoopTiming.lead)) < 1e-9, "turn timed from the report")
            if let later = LoopTiming.turnDelay(end: end, reported: min(end, reported + 0.05), age: age, rate: rate) { check(later <= delay, "a later report turns sooner") }
            if let faster = LoopTiming.turnDelay(end: end, reported: reported, age: age, rate: rate * 2) { check(faster <= delay, "faster playback turns sooner") }
        } else { check(false, "a sound report always gives a turn") }
        check(LoopTiming.turnDelay(end: end, reported: reported, age: 0, rate: 0) == nil && LoopTiming.turnDelay(end: end, reported: .nan, age: 0, rate: 1) == nil
              && LoopTiming.turnDelay(end: end, reported: reported, age: -1, rate: 1) == nil, "no turn from a paused or broken report")
        let glide = LoopTiming.projected(seconds: reported, age: age, rate: rate, end: end)
        check(glide >= reported - 1e-8 && glide <= end && glide <= reported + 0.35 * rate + 1e-8, "clock stays bounded")
        check(LoopTiming.projected(seconds: reported, age: 1000, rate: rate, end: end) ==
              LoopTiming.projected(seconds: reported, age: 0.35, rate: rate, end: end), "stale clock stops advancing")
        let preroll = LoopTiming.preroll(length: end - start, rate: rate)
        check(preroll >= 0 && preroll <= 0.1 && preroll * rate <= (end - start) * 0.25 + 1e-9, "bounded preroll")
        // Fine-tuning an edge keeps the loop inside the media and long enough; the other edge stays
        // unless it has to give way.
        let edge = Double(random.int(-200...Int(length * 12))) / 10
        let choice = random.int(0...3)
        let moved = ABLoop(start: start, end: end).placing(start: choice == 0 || choice == 2 ? edge : nil, end: choice == 1 || choice == 2 ? edge + 1 : (choice == 3 ? .nan : nil), duration: length)
        let movedEnd = moved.end ?? -1
        check(moved.start >= 0 && movedEnd <= length + 1e-9 && movedEnd - moved.start >= ABLoop.minimumLength - 1e-9, "a moved loop stays valid \(start)–\(end) → \(moved.start)–\(movedEnd)")
        if choice == 0, edge >= 0, edge <= end - ABLoop.minimumLength { check(moved.start == edge && moved.end == end, "A moves alone") }
        if choice == 1, edge + 1 >= start + ABLoop.minimumLength, edge + 1 <= length { check(moved.end == edge + 1 && abs(moved.start - start) < 1e-9, "B moves alone \(start) → \(moved.start)") }
        if choice == 3 { check(moved == ABLoop(start: start, end: end), "a bad edge changes nothing") }
        check(ABLoop(start: start).placing(end: 5, duration: length).end == nil, "B is not set by fine-tuning an open loop")
    }

    static func resumeChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        var book = ResumeBook(), reference: [String: Double] = [:]
        let keys = (0..<60).map { "Folder \($0 % 7)/Item \($0).mp4" }
        var now = Date(timeIntervalSince1970: 1_000_000)
        for _ in 0..<cases {
            now = now.addingTimeInterval(Double(random.int(1...100)))
            let key = random.pick(keys), duration = Double(random.int(1...20_000)), position = Double(random.int(0...20_500))
            book.record(key: key, name: "n", position: position, duration: duration, now: now)
            let clamped = min(position, duration)
            if duration >= ResumeBook.minimumDuration, clamped >= ResumeBook.minimumPosition, !ResumeBook.finished(position: clamped, duration: duration) { reference[key] = clamped }
            else if let old = reference[key], (clamped < ResumeBook.minimumPosition && clamped < old) || ResumeBook.finished(position: clamped, duration: duration) { reference[key] = nil }
            check(book.position(for: key) == reference[key], "resume differential for \(key)")
            if random.chance(2) {
                let from = "Folder \(random.int(0...6))", to = "Moved \(random.int(0...3))"
                book.relocate(from: from, to: to)
                var next: [String: Double] = [:]
                for (key, value) in reference { next[key.hasPrefix(from + "/") ? to + key.dropFirst(from.count) : key] = value }
                reference = next
                check(Set(book.points.keys) == Set(reference.keys), "relocate keys")
            }
        }
        if let data = try? JSONEncoder().encode(book) { check((try? ResumeBook.decode(data)) == book, "resume JSON round trip") }
        // Capacity: the oldest entry goes.
        var full = ResumeBook()
        for index in 0...ResumeBook.capacity { full.record(key: "k\(index)", name: "", position: 100, duration: 1000, now: Date(timeIntervalSince1970: Double(index))) }
        check(full.points.count == ResumeBook.capacity && full.position(for: "k0") == nil && full.position(for: "k\(ResumeBook.capacity)") == 100, "capacity LRU")
        check(full.recent(limit: 3).map(\.key) == ["k\(ResumeBook.capacity)", "k\(ResumeBook.capacity - 1)", "k\(ResumeBook.capacity - 2)"], "recent order")
        for bad in ["{\"points\":{\"a\":{\"position\":5,\"duration\":1,\"updated\":0,\"name\":\"\"}}}", "{\"points\":{\"\":{\"position\":1,\"duration\":5,\"updated\":0,\"name\":\"\"}}}", "[]", "{"] {
            check((try? ResumeBook.decode(Data(bad.utf8))) == nil, "damaged book refused: \(bad)")
        }
    }

    static func smartChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let kinds = ["video", "audio", "image", "pdf"], folders = ["A", "A/B", "A/B/C", "D"]
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        for _ in 0..<cases {
            let candidates = (0..<random.int(0...60)).map { index -> SmartCandidate in
                let folder = random.pick(folders)
                var ancestors: [String] = []
                for part in folder.split(separator: "/") { ancestors.append(ancestors.last.map { $0 + "/" + part } ?? String(part)) }
                return SmartCandidate(name: "File \(random.int(0...30)) \(random.pick(["Trip", "trip", "Tríp", "x"]))", kind: random.pick(kinds), ancestors: ancestors,
                                      modified: base.addingTimeInterval(-Double(random.int(0...90)) * 86_400 - 1), size: Int64(random.int(0...100)))
            }
            var rules = SmartRules()
            rules.kinds = Array(Set(kinds.filter { _ in random.chance(40) }))
            rules.folder = random.chance(50) ? random.pick(folders) : nil
            rules.includeSubfolders = random.chance(50)
            rules.nameContains = random.chance(30) ? "trip" : ""
            rules.modifiedWithinDays = random.chance(40) ? random.int(1...60) : nil
            rules.sort = random.pick(SmartRules.Sort.allCases)
            rules.limit = random.chance(30) ? random.int(1...20) : nil
            check((try? rules.validate()) != nil, "generated rules are valid")
            let result = SmartPlaylistEngine.evaluate(rules, candidates: candidates, now: base, entropy: random.next())
            let allowed = rules.kinds.isEmpty ? Set(kinds) : Set(rules.kinds)
            let reference = Set(candidates.indices.filter { index in
                let item = candidates[index]
                if !allowed.contains(item.kind) { return false }
                if let folder = rules.folder, !(rules.includeSubfolders ? item.ancestors.contains(folder) : item.ancestors.last == folder) { return false }
                if let days = rules.modifiedWithinDays, item.modified < base.addingTimeInterval(-Double(days) * 86_400) { return false }
                if !rules.nameContains.isEmpty, item.name.range(of: rules.nameContains, options: [.caseInsensitive, .diacriticInsensitive]) == nil { return false }
                return true
            })
            check(Set(result).isSubset(of: reference) && Set(result).count == result.count, "smart subset without duplicates")
            check(result.count == min(reference.count, rules.limit ?? Int.max), "smart count")
            switch rules.sort {
            case .newest: check(zip(result, result.dropFirst()).allSatisfy { candidates[$0].modified >= candidates[$1].modified }, "newest order")
            case .oldest: check(zip(result, result.dropFirst()).allSatisfy { candidates[$0].modified <= candidates[$1].modified }, "oldest order")
            case .largest: check(zip(result, result.dropFirst()).allSatisfy { candidates[$0].size >= candidates[$1].size }, "size order")
            case .name, .random: break
            }
        }
        var bad = SmartRules(); bad.kinds = ["folder"]; check((try? bad.validate()) == nil, "rules include files, not folders")
        bad = SmartRules(); bad.limit = 0; check((try? bad.validate()) == nil, "limit range")
    }
}

/// Frame-by-frame math under random rates, times and ranges.
enum FrameChecks {
    static func run(seed: UInt64, cases: Int) {
        check(FrameMath.frame(at: 1, fps: 30) == 30, "frame at 1 s")
        check(FrameMath.timecode(61.5, fps: 30) == "1:01:15", "timecode " + FrameMath.timecode(61.5, fps: 30))
        check(FrameMath.timecode(3723.04, fps: 25) == "1:02:03:01", "hour timecode")
        check(FrameMath.rate(height: 0) == 1 && FrameMath.rate(height: 1) == 0.01, "rate ends")
        check(FrameMath.frames(from: 10, to: 4, every: 2, limit: 100) == [4, 6, 8, 10], "range")
        var random = Random(state: seed)
        let rates = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60, 120, 240, 0, .nan, .infinity, -5, 5000]
        for _ in 0..<cases {
            let fps = random.pick(rates), duration = random.chance(5) ? .nan : Double(random.int(1...400_000)) / 100
            let count = FrameMath.count(duration: duration, fps: fps)
            guard duration.isFinite else { check(count == 0, "no frames without a duration"); continue }
            check(count >= 1, "frames counted")
            let frame = random.int(-10...(count + 10))
            let time = FrameMath.time(ofFrame: frame, fps: fps, duration: duration)
            check(time >= 0 && time <= duration, "frame time inside")
            let clamped = min(max(0, frame), count - 1)
            let back = FrameMath.frame(at: time, fps: fps)
            check(back == clamped || time == duration && back <= clamped, "frame \(frame) → \(time) s → \(back) (fps \(fps), duration \(duration))")
            let seconds = Double(random.int(0...1_000_000)) / 997
            check(!FrameMath.timecode(seconds, fps: fps).isEmpty, "timecode")
            let height = Double(random.int(-200...1200)) / 1000
            let rate = FrameMath.rate(height: height)
            check(rate >= 0.01 && rate <= 1, "rate bounds")
            check(FrameMath.rate(height: height + 0.05) <= rate, "higher is slower")
            let from = random.int(-50...5000), to = random.int(-50...5000), every = random.int(-3...40), limit = random.int(0...700)
            let frames = FrameMath.frames(from: from, to: to, every: every, limit: limit)
            check(frames.count <= max(0, limit) && frames.allSatisfy { $0 >= 0 } && zip(frames, frames.dropFirst()).allSatisfy { $0 < $1 }, "range ordered and bounded")
        }
    }
}

/// Export planning (ExportPlanning.swift): sizes, bit rates, frame rates, GIF frame times and the
/// estimates, under fuzzing.
enum ExportChecks {
    static func run(seed: UInt64, cases: Int) {
        let hd = ExportPlanning.size(width: 3840, height: 2160, maxSide: 1920)
        check(hd.width == 1920 && hd.height == 1080, "4K to 1080p \(hd)")
        let odd = ExportPlanning.size(width: 1081, height: 721, maxSide: nil)
        check(odd.width == 1080 && odd.height == 720, "even sides, never upscaled \(odd)")
        check(ExportPlanning.size(width: 640, height: 360, maxSide: 1920) == (640, 360), "no upscale")
        check(ExportPlanning.frameRate(source: 59.94, chosen: 30) == 30 && ExportPlanning.frameRate(source: 24, chosen: 60) == 24 && ExportPlanning.frameRate(source: 120, chosen: nil) == 60, "frame rates")
        var settings = VideoExportSettings(); settings.codec = .h264; settings.quality = .high
        let h264 = ExportPlanning.videoBitrate(width: 1920, height: 1080, fps: 30, settings: settings)
        settings.codec = .hevc
        let hevc = ExportPlanning.videoBitrate(width: 1920, height: 1080, fps: 30, settings: settings)
        check(h264 > 6_000_000 && h264 < 9_000_000 && hevc < h264, "1080p30 rates \(h264) \(hevc)")
        settings.quality = .tiny
        check(ExportPlanning.videoBitrate(width: 1920, height: 1080, fps: 30, settings: settings) < hevc, "smaller quality, fewer bits")
        settings.customMbps = 5
        check(ExportPlanning.videoBitrate(width: 1920, height: 1080, fps: 30, settings: settings) == 5_000_000, "custom rate")
        func gifTimes(duration: Double, settings: GIFExportSettings) -> [Double] { ExportPlanning.GIFFramePlan(duration: duration, settings: settings)?.map(\.sourceTime) ?? [] }
        var gif = GIFExportSettings(); gif.frameRate = 10; gif.speed = 1
        check(gifTimes(duration: 2, settings: gif).count == 20, "2 s at 10 fps")
        gif.speed = 2
        check(gifTimes(duration: 2, settings: gif).count == 10, "twice as fast, half the frames")
        gif.speed = 1; gif.boomerang = true
        let boomerang = gifTimes(duration: 2, settings: gif)
        check(boomerang.count == 38 && boomerang[19] > boomerang[20] && boomerang.last == boomerang[1], "boomerang goes back without repeating its ends")
        check(ExportPlanning.GIFFramePlan(duration: 2, settings: gif)?.allSatisfy { $0.hundredths == 10 } == true, "10 fps delay")
        var random = Random(state: seed)
        func number() -> Double {
            switch random.int(0...9) { case 0: return .nan; case 1: return .infinity; case 2: return -Double(random.int(0...100)); default: return Double(random.int(0...100_000)) / 10 }
        }
        for _ in 0..<cases {
            let size = ExportPlanning.size(width: number(), height: number(), maxSide: random.chance(30) ? nil : number())
            check(size.width >= 2 && size.height >= 2 && size.width % 2 == 0 && size.height % 2 == 0 && size.width <= 3840 && size.height <= 3840, "size bounds \(size)")
            var video = VideoExportSettings()
            video.codec = random.pick(VideoCodecChoice.allCases); video.quality = random.pick(VideoQuality.allCases)
            if random.chance(20) { video.customMbps = number() }
            let rate = ExportPlanning.videoBitrate(width: random.int(-10...8000), height: random.int(-10...8000), fps: number(), settings: video)
            check(rate >= 100_000 && rate <= 200_000_000, "bit rate bounds \(rate)")
            check(ExportPlanning.videoBytes(duration: number(), videoBitrate: rate, audioKbps: random.int(-10...400)) >= 0, "bytes not negative")
            let fps = ExportPlanning.frameRate(source: number(), chosen: random.chance(30) ? nil : number())
            check(fps >= 1 && fps <= 60, "fps bounds \(fps)")
            var settings = GIFExportSettings()
            settings.frameRate = number(); settings.speed = number(); settings.boomerang = random.chance(50)
            let duration = number()
            let times = gifTimes(duration: duration, settings: settings)
            check(times.count <= ExportPlanning.gifFrameLimit, "frame limit")
            check(times.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= max(0, duration) }, "times inside the media")
            if duration.isFinite, duration > 0 { check(!times.isEmpty, "a GIF of something has a frame") }
            check(ExportPlanning.GIFFramePlan(duration: duration, settings: settings)?.allSatisfy { (2...65_535).contains($0.hundredths) } ?? true, "delay bounds")
        }
        print("EXPORT_PLANNING_FUZZ cases=\(cases)")
    }
}
