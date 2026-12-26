// Host checks for the playback engine's pure parts: the transport state machine (every order of
// events), the seek queue, sound shaping, remembered choices, and the subtitle and lyrics parsers.
import Foundation
import Core

enum PlayerEngineChecks {
    static func run(seed: UInt64, cases: Int) {
        transport(seed: seed, cases: cases)
        seeks(seed: seed &+ 1, cases: cases)
        sound(seed: seed &+ 2)
        choices(seed: seed &+ 3, cases: max(2_000, cases / 10))
        markup()
        lyrics(seed: seed &+ 4, cases: max(500, cases / 100))
        speeds()
        names()
        print("PLAYER_ENGINE cases=\(cases)")
    }

    // MARK: Transport

    /// Every event in every order from every reachable state, then long random runs.
    static func transport(seed: UInt64, cases: Int) {
        typealias Event = (name: String, apply: (inout PlaybackTransport) -> Void)
        let events: [Event] = [
            ("open", { $0.open() }), ("opened", { $0.opened() }), ("play", { $0.play() }), ("run", { $0.run() }), ("pause", { $0.pause() }),
            ("beginScrub", { $0.beginScrub() }), ("endScrub", { $0.endScrub() }), ("playAfterSeek", { $0.playAfterSeek() }), ("seekFailed", { $0.seekFailed() }),
            ("seekDropped", { $0.seekDropped() }), ("reachEnd", { $0.reachEnd() }), ("leaveEnd", { $0.leaveEnd() }),
            ("cover", { if $0.cover() { $0.pause(keepingResume: true) } }), ("uncover", { if $0.uncover(), $0.play() { $0.run() } }),
            ("interrupt", { if $0.interrupt(pausedMomentsAgo: false) { $0.pause(keepingResume: true) } }),
            ("resume", { if $0.endInterruption(shouldResume: true), $0.play() { $0.run() } }), ("denied", { _ = $0.endInterruption(shouldResume: false) }), ("close", { $0.close() }),
        ]
        func holds(_ state: PlaybackTransport, _ path: String) {
            if state.running { check(state.wantsPlay && !state.suspended && !state.scrubbing && !state.closed && !state.ended, "running only when nothing holds it: \(path)") }
            if state.closed { check(!state.running && !state.scrubbing && !state.wantsPlay, "closed is silent: \(path)") }
            if state.suspended { check(!state.running, "covered or interrupted is silent: \(path)") }
        }
        var seen: [PlaybackTransport] = [], next = [PlaybackTransport(playing: true), PlaybackTransport(playing: false)], edges = 0
        while let state = next.popLast() {
            guard !seen.contains(state) else { continue }
            seen.append(state)
            for event in events {
                var after = state; event.apply(&after); edges += 1
                holds(after, "\(state) → \(event.name)")
                if state.closed { check(after.phase == .closed && !after.running, "nothing reopens a closed player: \(event.name)") }
                if !seen.contains(after) { next.append(after) }
            }
        }
        check(seen.count < 400, "a small machine: \(seen.count) states")
        print("PLAYER_TRANSPORT states=\(seen.count) edges=\(edges)")

        func after(_ names: [String], playing: Bool = true) -> PlaybackTransport {
            var state = PlaybackTransport(playing: playing)
            for name in names { events.first { $0.name == name }!.apply(&state) }
            return state
        }
        let live = ["open", "opened", "run"]
        check(after(live).running && !after(live, playing: false).running, "opens as asked")
        check(after(live + ["beginScrub"]).wouldPlay && !after(live + ["beginScrub"]).running, "a drag holds it and remembers")
        check(after(live + ["beginScrub", "endScrub", "play", "run"]).running, "it plays on after a drag")
        check(!after(live + ["beginScrub", "pause", "endScrub"]).wouldPlay, "paused during a drag, it stays paused")
        check(after(["open", "opened", "beginScrub"]).wouldPlay, "a drag before the first picture does not lose the autoplay")
        check(!after(live + ["beginScrub", "endScrub", "seekFailed"]).wouldPlay, "a seek that failed plays nothing old")
        check(after(live + ["cover", "interrupt", "uncover"]).running == false && after(live + ["cover", "interrupt", "uncover", "resume"]).running, "both reasons must end")
        check(!after(live + ["interrupt", "denied"]).wouldPlay && !after(live + ["cover", "pause", "uncover"]).running, "a refusal or a pause cancels the resume")
        check(after(live + ["reachEnd"]).ended && !after(live + ["reachEnd"]).wouldPlay && !after(live + ["reachEnd", "beginScrub"]).ended, "the end, and back from it")
        var random = Random(state: seed), state = PlaybackTransport(playing: true)
        for index in 0..<cases {
            // A person's last word counts while nothing else interferes.
            let event = random.pick(events); event.apply(&state); holds(state, event.name)
            if state.closed || index % 40 == 0 { state = PlaybackTransport(playing: random.chance(50)) }
        }
        for failed in [true, false] { for waiting in [true, false] {
            check(after(live).activity(failed: failed, ready: true, waiting: waiting, seeking: false) == (failed ? .failed : waiting ? .buffering : .playing), "activity")
        } }
        check(after(live + ["beginScrub"]).activity(failed: false, ready: true, waiting: true, seeking: true) == .scrubbing && after(live + ["cover"]).activity(failed: false, ready: true, waiting: false, seeking: false) == .suspended
              && after(["open"]).activity(failed: false, ready: false, waiting: true, seeking: false) == .opening && after(live + ["close"]).activity(failed: true, ready: true, waiting: true, seeking: true) == .closed, "activity order")
    }

    // MARK: Seeks

    /// A decoder that answers late, out of order or not at all still ends at the newest place.
    static func seeks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<max(200, cases / 50) {
            var queue = SeekQueue(), asked: Double?, shown: Double?, flight: (token: Int, target: Double)?, old: [Int] = [], refused = false
            for _ in 0..<random.int(5...120) {
                switch random.int(0...5) {
                case 0, 1, 2:
                    let target = Double(random.int(0...10_000)) / 10
                    queue.ask(target); asked = target
                case 3 where flight != nil:
                    let landing = queue.land(flight!.token, finished: random.chance(90), seconds: random.chance(50) ? Double(random.int(0...400)) / 1000 : nil)
                    check(landing != .stale, "the seek under way is known")
                    if case let .settled(finished) = landing { shown = flight!.target; refused = !finished }
                    old.append(flight!.token); flight = nil
                case 4 where !old.isEmpty: check(queue.land(random.pick(old), finished: true) == .stale, "an old answer changes nothing")
                case 5 where random.chance(20):
                    if let token = flight?.token { old.append(token) }
                    queue.cancel(); flight = nil; asked = nil; shown = nil
                    check(!queue.busy, "cancelled")
                default: break
                }
                if let order = queue.start() {
                    check(flight == nil, "one seek at a time"); check(order.target == asked, "always the newest place")
                    flight = order; shown = nil; refused = false
                }
                check(queue.inFlight == flight?.token, "the queue knows what is under way")
            }
            while let current = flight {
                old.append(current.token); flight = nil
                switch queue.land(current.token, finished: true) {
                case .next: flight = queue.start()
                case .settled: shown = current.target
                case .stale: check(false, "lost seek")
                }
            }
            if let asked { check((shown == asked || refused) && !queue.busy, "it ends where it was asked to: \(String(describing: shown)) \(asked)") }
        }
        var slow = SeekQueue(); slow.ask(1); let first = slow.start()!
        check(slow.overdue(first.token, dragging: false) == .waitForDecoder && slow.overdue(first.token, dragging: false) == .abandon, "one extension")
        check(slow.overdue(first.token + 1, dragging: false) == nil && slow.overdue(first.token, dragging: true) == .supersede, "a drag does not wait")
        check(slow.slack(duration: 3600) == 0.08 && slow.slack(duration: 1) == 0.04, "exact enough while seeks are fast")
        _ = slow.land(first.token, finished: true, seconds: 0.4)
        check(slow.slack(duration: 3600) == 12 && slow.slack(duration: 10) == 0.3 && slow.slack(duration: 3600, streamed: true) == 0.5 && slow.slack(duration: .nan) == 0, "a slow file shows nearby pictures")
    }

    // MARK: Sound

    static func sound(seed: UInt64) {
        let rate = 48_000.0
        check(SoundSettings().neutral && !SoundSettings(boost: 3).neutral && SoundSettings(boost: 99).boost == 12 && SoundSettings(boost: .nan).boost == 0, "settings are bounded")
        check((try? JSONDecoder().decode(SoundSettings.self, from: Data("{\"profile\":\"later\",\"boost\":6}".utf8))) == SoundSettings(boost: 6), "an unknown profile is the standard one")
        for profile in SoundProfile.allCases where profile != .night {
            for frequency in [50.0, 110, 250, 1_000, 2_600, 6_000, 12_000] {
                var shaper = SoundShaper(SoundSettings(profile: profile), sampleRate: rate)
                var tone = (0..<24_000).map { Float(0.1 * sin(2 * .pi * frequency * Double($0) / rate)) }
                tone.withUnsafeMutableBufferPointer { samples in
                    for block in 0..<24 { _ = shaper.process([samples.baseAddress! + block * 1_000], frames: 1_000) }
                }
                let power = tone.suffix(12_000).reduce(0.0) { $0 + Double($1) * Double($1) } / 12_000
                let measured = 10 * log10(power / 0.005), wanted = SoundSettings(profile: profile).gain(at: frequency)
                check(abs(measured - wanted) < 0.35, "\(profile) at \(frequency) Hz: \(measured) dB, equalizer \(wanted) dB")
            }
        }
        func level(_ settings: SoundSettings, _ amplitude: Double) -> Double {
            var shaper = SoundShaper(settings, sampleRate: rate), peak: Float = 0
            for block in 0..<60 {
                var left = (0..<800).map { Float(amplitude * sin(2 * .pi * 1_000 * Double(block * 800 + $0) / rate)) }, right = left.map { $0 * 0.5 }
                left.withUnsafeMutableBufferPointer { a in right.withUnsafeMutableBufferPointer { b in
                    let value = shaper.process([a.baseAddress!, b.baseAddress!], frames: 800); if block > 50 { peak = max(peak, value) }
                } }
                check(zip(left, right).allSatisfy { abs($0 * 0.5 - $1) < 0.02 || abs($0) > 0.79 }, "the picture between left and right stays")
            }
            return Double(peak)
        }
        let night = SoundSettings(profile: .night)
        check(level(night, 0.01) > 0.018 && level(night, 0.9) < 0.4 && level(night, 0.9) > level(night, 0.05), "night: quiet up, loud down, order kept")
        check(abs(level(SoundSettings(boost: 6), 0.1) - 0.1995) < 0.003, "six decibels are twice as loud")
        // Whatever comes in (also from a damaged file), nothing above full scale goes out.
        var random = Random(state: seed)
        for profile in SoundProfile.allCases {
            var shaper = SoundShaper(SoundSettings(profile: profile, boost: 12), sampleRate: random.pick([44_100, 48_000, 96_000, 0, .nan]))
            for _ in 0..<200 {
                var block = (0..<512).map { _ in random.chance(1) ? random.pick([Float.nan, .infinity, -.infinity, 1e30, -4]) : Float(random.int(-1000...1000)) / 1000 }
                let loudest = block.withUnsafeMutableBufferPointer { shaper.process([$0.baseAddress!, $0.baseAddress! + 1], frames: 256, stride: 2) }
                check(block.allSatisfy { $0.isFinite && abs($0) <= 1 } && loudest <= 1, "never past full scale")
            }
        }
        // A thirty-second stereo stretch, as much work as the audio thread ever has.
        var shaper = SoundShaper(SoundSettings(profile: .voices, boost: 6), sampleRate: rate), buffer = [Float](repeating: 0.2, count: 2 * 1_024)
        let begun = Date()
        for _ in 0..<1_400 { buffer.withUnsafeMutableBufferPointer { _ = shaper.process([$0.baseAddress!, $0.baseAddress! + 1_024], frames: 1_024) } }
        print(String(format: "PLAYER_SOUND 30 s of stereo in %.0f ms", Date().timeIntervalSince(begun) * 1000))
    }

    // MARK: Choices

    static func choices(seed: UInt64, cases: Int) {
        var random = Random(state: seed), book = ResumeBook(), reference: [String: MediaChoices] = [:]
        let keys = (0..<40).map { "Folder \($0 % 5)/Item \($0).mp4" }
        for step in 0..<cases {
            let key = random.pick(keys), now = Date(timeIntervalSince1970: Double(step))
            var value = MediaChoices()
            if random.chance(60) { value.rate = random.pick([0.5, 1.5, 2]) }
            if random.chance(40) { value.subtitle = random.pick(["off", "external:Film.srt", "embedded:0"]); value.subtitleDelay = Double(random.int(-30...30)) }
            if random.chance(10) { value.soundProfile = "night"; value.soundBoost = 6 }
            let changed = book.choose(value, for: key, now: now)
            var old = reference[key]; old?.updated = value.updated
            check(changed == ((old ?? MediaChoices()) != value), "a change is one, and only one")
            reference[key] = value.isEmpty ? nil : value
            if random.chance(2) {
                let from = "Folder \(random.int(0...4))", to = "Moved \(random.int(0...2))"
                book.relocate(from: from, to: to)
                reference = reference.reduce(into: [:]) { result, item in result[item.key.hasPrefix(from + "/") ? to + item.key.dropFirst(from.count) : item.key] = item.value }
                check(Set(book.choices.keys) == Set(reference.keys), "choices follow a move")
            }
        }
        book.record(key: "a", name: "a", position: 100, duration: 1000, now: Date(timeIntervalSince1970: 5))
        check((try? ResumeBook.decode(book.encoded())) == book, "round trip")
        var wild = MediaChoices(); wild.rate = 99; wild.subtitleDelay = .infinity; wild.audio = String(repeating: "x", count: 5_000)
        check(!book.choose(wild, for: "wild", now: Date(timeIntervalSince1970: 1)), "nothing usable is nothing")
        let damaged = "{\"points\":{},\"choices\":{\"a\":{\"rate\":\"fast\"},\"b\":{\"rate\":2,\"updated\":5},\"c\":7}}"
        check((try? ResumeBook.decode(Data(damaged.utf8)))?.choices.keys.sorted() == ["b"], "one damaged choice does not lose the book")
        check((try? ResumeBook.decode(Data("{\"points\":{}}".utf8))) == ResumeBook() && (try? ResumeBook().encoded()) == Data("{\"points\":{}}".utf8), "older books open, empty ones look the same")
        var full = ResumeBook(), one = MediaChoices(); one.rate = 2
        for index in 0...ResumeBook.choiceCapacity { full.choose(one, for: "k\(index)", now: Date(timeIntervalSince1970: Double(index))) }
        check(full.choices.count == ResumeBook.choiceCapacity && full.choices["k0"] == nil, "the oldest choice goes")
    }

    // MARK: Subtitles

    static func markup() {
        func only(_ text: String, _ format: SubtitleFormat = .srt) -> String? {
            switch format {
            case .vtt: return (try? SubtitleTrack.parse("WEBVTT\n\n00:01.000 --> 00:02.000\n" + text + "\n", format: .vtt))?.text(at: 1.5)
            case .ass: return (try? SubtitleTrack.parse("[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,," + text + "\n", format: .ass))?.text(at: 1.5)
            default: return (try? SubtitleTrack.parse("1\n00:00:01,000 --> 00:00:02,000\n" + text + "\n", format: format))?.text(at: 1.5)
            }
        }
        let cases: [(String, SubtitleFormat, String?)] = [
            ("I <3 you", .srt, "I <3 you"), ("a < b > c", .srt, "a < b > c"), ("<i>Hi</i> <font color=\"red\">there</font>", .srt, "Hi there"), ("{\\an8}Top {laughs}", .srt, "Top {laughs}"),
            ("&amp;lt; &lt;b&gt; &#39;x&#x27; &nbsp;", .srt, "&lt; <b> 'x'"), ("R&D; AT&T &unknown;", .srt, "R&D; AT&T &unknown;"), ("<v Roger>One <00:01.500>two", .vtt, "One two"),
            ("{\\p1}m 0 0 l 100 0 100 100{\\p0}Sign", .ass, "Sign"), ("{\\p1}m 0 0 l 100 0", .ass, nil), ("{\\pos(10,20)\\i1}Hi{\\i0}\\Nthere", .ass, "Hi\nthere"), ("<i>unclosed <i", .srt, "unclosed <i"),
        ]
        for (text, format, wanted) in cases { check(only(text, format) == wanted, "\(format) \(text) → \(only(text, format) ?? "nil")") }
        let glued = try? SubtitleTrack.parse("1\n00:00:01,000 --> 00:00:02,000\nOne\n2\n00:00:02,000 --> 00:00:03,000\nTwo\n", format: .srt)
        check(glued?.cues.map(\.text) == ["One", "Two"], "a number before the next time is not text: \(glued?.cues.map(\.text) ?? [])")
        let number = try? SubtitleTrack.parse("1\n00:00:01,000 --> 00:00:02,000\n1984\n\n2\n00:00:02,000 --> 00:00:03,000\nTwo\n", format: .srt)
        check(number?.cues.map(\.text) == ["1984", "Two"], "a number that is the text stays")
        for bad in ["00:61,000 --> 00:62,000", "1:2:3:4 --> 5", "00:00:01.0000 --> 00:00:02", "00:01, --> 00:02", "12 --> 13", "00:01 left --> 00:02", "00:02 --> 00:01"] {
            check((try? SubtitleTrack.parse(bad + "\nx\n", format: .srt))?.cues.isEmpty == true, "not a time: \(bad)")
        }
        check((try? SubtitleTrack.parse("1:2 --> 00:00:02.5  X1:0 --> no\nx", format: .srt))?.cues.isEmpty == true, "two arrows are text")
    }

    static func lyrics(seed: UInt64, cases: Int) {
        let song = try? SubtitleTrack.parse("[ar:Someone]\n[offset:+500]\n[00:10.50][01:00:50]Chorus\n[00:12.00]Verse <00:12.40>one\n[00:14]\n[75:00.1]Late\nno time\n", format: .lrc)
        check(song?.cues.map(\.text) == ["Chorus", "Verse one", "Chorus", "Late"], "lyrics: \(song?.cues.map(\.text) ?? [])")
        check(song?.cues[0].start == 10 && song?.cues[0].end == 11.5 && song?.cues[1].end == 13.5 && song?.cues[2].end == 70 && song?.cues[3].start == 4_499.6, "times: \(song?.cues ?? [])")
        check(SubtitleFormat.from(extension: "LRC") == .lrc, "extension")
        var random = Random(state: seed)
        let pieces = ["[", "]", "[00:12.5]", "[1:2:3]", ":", ".", "offset:", "la", "\n", "9999", "-", "é", "<", ">", " "]
        for _ in 0..<cases {
            let track = try? SubtitleTrack.parse((0..<random.int(0...60)).map { _ in random.pick(pieces) }.joined(), format: .lrc)
            check(track != nil && track!.cues.allSatisfy { $0.end > $0.start && $0.start >= 0 && !$0.text.isEmpty }, "lyrics never fail")
        }
    }

    // MARK: Speed

    static func speeds() {
        check(PlaybackSpeed.presets == PlaybackSpeed.presets.sorted() && PlaybackSpeed.presets.allSatisfy(PlaybackSpeed.range.contains) && PlaybackSpeed.presets.contains(1), "presets")
        // Fine steps go through every speed and end at the limits, on round numbers, there and back.
        var value = PlaybackSpeed.range.lowerBound, seen = [value]
        while value < PlaybackSpeed.range.upperBound, seen.count < 200 { value = PlaybackSpeed.stepped(value, by: 1); seen.append(value) }
        check(value == 4 && seen.count == 1 + 38 + 20 && zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 } && seen.contains(1) && seen.contains(2), "steps up: \(seen)")
        var back = [value]
        while value > PlaybackSpeed.range.lowerBound, back.count < 200 { value = PlaybackSpeed.stepped(value, by: -1); back.append(value) }
        check(back.reversed() == seen, "steps down are the same")
        check(PlaybackSpeed.stepped(1.03, by: 1) == 1.05 && PlaybackSpeed.stepped(1.03, by: -1) == 1 && PlaybackSpeed.stepped(4, by: 1) == 4 && PlaybackSpeed.stepped(0.1, by: -1) == 0.1, "from between two steps, and at the limits")
        for step in 0...1000 {
            let place = Double(step) / 1000, speed = PlaybackSpeed.speed(at: place)
            check(PlaybackSpeed.range.contains(speed) && abs(PlaybackSpeed.fraction(of: speed) - place) < 0.13, "slider at \(place): \(speed)")
        }
        check(PlaybackSpeed.speed(at: PlaybackSpeed.fraction(of: 1)) == 1 && PlaybackSpeed.speed(at: 0) == 0.1 && PlaybackSpeed.speed(at: 1) == 4 && PlaybackSpeed.speed(at: .nan) == 1, "slider marks")
        for bad in [Double.nan, .infinity, -.infinity] { check(PlaybackSpeed.bounded(bad) == 1, "nonsense is the usual speed") }
        check(PlaybackSpeed.bounded(9) == 4 && PlaybackSpeed.bounded(0) == 0.1 && PlaybackSpeed.label(1) == "1×", "bounds and label")
    }

    // MARK: Files beside a video

    static func names() {
        func found(_ names: [String], _ media: String, lyrics: Bool = false, whole: Bool = false) -> [String] { SubtitleNames.matching(names, media: media, lyrics: lyrics, whole: whole) }
        let folder = ["Film 2.srt", "Film.en.srt", "film.SRT", "Film (Arabic).ass", "Film.mp4", "Film Noir.srt", "Film English.vtt", "Filmed.srt", "Film.2.srt", "Film.lrc", "Film-forced.srt", "Film.txt", ".srt"]
        let match = found(folder, "Film.mp4")
        check(match.first == "film.SRT" && Set(match) == ["film.SRT", "Film.en.srt", "Film (Arabic).ass", "Film English.vtt", "Film-forced.srt"], "a film's own subtitles: \(match)")
        check(found(["Song.lrc", "Song.srt"], "Song.m4a", lyrics: true) == ["Song.lrc", "Song.srt"], "lyrics belong to a song")
        check(found(["English.vtt", "Play.m3u8"], "Play.m3u8", whole: true) == ["English.vtt"], "a saved stream's folder is all its own")
        check(found((0..<100).map { "Film.\(["en", "ar", "fr"][$0 % 3]).\($0)x.srt" }, "Film.mp4").count == 32, "bounded")
        let english = Locale(identifier: "en_US")
        check(SubtitleNames.title("Film.en.srt", media: "Film.mp4", locale: english) == "English · SRT", "language: \(SubtitleNames.title("Film.en.srt", media: "Film.mp4", locale: english))")
        check(SubtitleNames.title("Film.en.sdh.srt", media: "Film.mp4", locale: english) == "English SDH · SRT" && SubtitleNames.title("Film.srt", media: "Film.mp4", locale: english) == "Film · SRT", "notes and plain names")
    }
}
