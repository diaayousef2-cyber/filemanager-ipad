import XCTest
@testable import FileManagerCore

final class PlaybackPolicyTests: XCTestCase {
    func testVLCRepeatClockRejectsImpossibleInterpolationAndFalseWrap() {
        var clock = VLCRepeatClock()
        clock.reset(seconds: 0, at: 100)
        for i in 1...40 {
            let t = Double(i) / 20
            XCTAssertNil(clock.accept(6157.071, at: 100 + t, rate: 1, end: 3600))
            XCTAssertNil(clock.accept(t + 4, at: 100 + t, rate: 1, end: 3600))
            XCTAssertEqual(clock.accept(t, at: 100 + t, rate: 1, end: 3600) ?? -1, t, accuracy: 0.000001)
        }
        XCTAssertNil(clock.accept(0.05, at: 102.05, rate: 1, end: 3600))
        clock.reset(seconds: 1.9, at: 20)
        XCTAssertNil(clock.accept(0.01, at: 20.01, rate: 1, end: 2))
        XCTAssertEqual(clock.accept(0.02, at: 20.12, rate: 1, end: 2, mayWrap: true), 0.02)
        clock.reset(seconds: 0, at: 30)
        for i in 1...100 {
            _ = clock.accept(Double(i) * 0.09, at: 30 + Double(i) * 0.01, rate: 1, end: 3600)
        }
        XCTAssertLessThan(clock.seconds ?? 100, 1.2, "small biases cannot accumulate")
    }

    func testNativeRepeatAcceptsLateFirstReportWithoutFalseEarlyWrap() {
        var clock = VLCRepeatClock()
        clock.reset(seconds: 1.82, at: 10)
        XCTAssertNil(clock.accept(0.15, at: 10.03, rate: 1, end: 2, mayWrap: true))
        XCTAssertEqual(clock.accept(0.15, at: 10.22, rate: 1, end: 2, mayWrap: true), 0.15)
        XCTAssertEqual(clock.accept(0.25, at: 10.32, rate: 1, end: 2, mayWrap: true), 0.25)
        clock.reset(seconds: 1.82, at: 20)
        XCTAssertNil(clock.accept(0.15, at: 20.22, rate: 1, end: 2, mayWrap: false))
        XCTAssertNil(clock.accept(1.1, at: 20.22, rate: 1, end: 2, mayWrap: true))
    }

    func testLoopbackRequestsRefuseTraversalAndParseRanges() {
        let token = "AbCdEfGhIjKlMnOpQrStUv01"
        func parse(_ target: String, _ headers: [String] = []) -> LoopbackHTTP.Parsed {
            LoopbackHTTP.parse(Array((["GET " + target + " HTTP/1.1"] + headers + ["", ""]).joined(separator: "\r\n").utf8))
        }
        guard case let .request(request, _) = parse("/\(token)/video/seg%20001.ts", ["Range: bytes=10-19"]) else { return XCTFail("valid request") }
        XCTAssertEqual(request.path, ["video", "seg 001.ts"]); XCTAssertEqual(request.range, .from(10, through: 19))
        for evil in ["..", "%2e%2e", "a%2Fb", "a%00", "a%5Cb"] {
            if case .request = parse("/\(token)/" + evil) { XCTFail("accepted \(evil)") }
        }
        XCTAssertEqual(LoopbackHTTP.slice(.suffix(5), size: 3), .partial(0, 2))
        XCTAssertEqual(LoopbackHTTP.slice(.from(3, through: nil), size: 3), .unsatisfiable)
    }

    func testSubtitlesInAllThreeFormats() throws {
        let srt = try SubtitleTrack.parse("1\n00:00:01,000 --> 00:00:02,000\n<b>Hi</b>\n")
        XCTAssertEqual(srt.text(at: 1.5), "Hi")
        let vtt = try SubtitleTrack.parse("WEBVTT\n\n00:01.000 --> 00:02.000 align:start\nYo &amp; you\n")
        XCTAssertEqual(vtt.text(at: 1.1), "Yo & you")
        let ass = try SubtitleTrack.parse("[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,,{\\i1}One\\Ntwo\n")
        XCTAssertEqual(ass.text(at: 1.5), "One\ntwo")
        XCTAssertNil(ass.text(at: 2))
    }

    func testEditTimeMapThroughTrimAndSpeed() throws {
        var edits = VideoEdits(); edits.trimStart = 10; edits.trimEnd = 30; edits.speed = 2
        let map = try XCTUnwrap(EditTimeMap(edits: edits, duration: 60))
        XCTAssertEqual(map.duration, 10)
        XCTAssertEqual(map.edited(fromSource: 20), 5); XCTAssertEqual(map.source(fromEdited: 5), 20)
        XCTAssertEqual(map.edited(fromSource: 0), 0); XCTAssertEqual(map.source(fromEdited: 99), 30)
        edits.trimEnd = 5; XCTAssertNil(EditTimeMap(edits: edits, duration: 60))
    }

    func testLoopTapsAndSwipe() throws {
        var loop = ABLoop.next(nil, at: 5, duration: 60)
        loop = ABLoop.next(loop, at: 3, duration: 60)
        XCTAssertEqual(loop, ABLoop(start: 3, end: 5))
        XCTAssertEqual(LoopTiming.target(5.01, start: 3, end: 5, full: false), 3, "a seek past B lands at A")
        XCTAssertEqual(LoopTiming.target(4, start: 3, end: 5, full: false), 4)
        XCTAssertEqual(loop?.placing(end: 3.05, duration: 60), ABLoop(start: 3, end: 3 + ABLoop.minimumLength), "B stops short of A")
        XCTAssertEqual(LoopTiming.turnDelay(end: 5, reported: 4.8, age: 0.05, rate: 1) ?? -1, 0.12, accuracy: 1e-9)
        XCTAssertNil(LoopTiming.turnDelay(end: 5, reported: 3, age: 0, rate: 1), "a far end waits for a later report")
        XCTAssertEqual(LoopTiming.target(59.99, start: 0, end: 60, full: true), 0, "the very end of a repeating item is its start")
        let line = try XCTUnwrap(LoopTimeline(start: 3, end: 5))
        XCTAssertEqual(line.media(at: 4), 4); XCTAssertEqual(line.media(at: 5), 3); XCTAssertEqual(line.media(at: 8.5), 4.5, accuracy: 1e-9)
        XCTAssertEqual(line.pass(at: 4), 0); XCTAssertEqual(line.pass(at: 5.1), 1); XCTAssertEqual(line.repeats, LoopTimeline.maxRepeats)
        XCTAssertEqual(LoopTimeline(start: 0, end: 2, quick: true)?.repeats, LoopTimeline.quickRepeats, "a quick timeline opens at once")
        XCTAssertEqual(LoopTimeline(start: 0, end: 600)?.repeats, 2)
        XCTAssertNil(LoopTimeline(start: 3, end: 3.1), "shorter than a loop")
        let taking = try XCTUnwrap(LoopTimeline(start: 3, end: 5, lead: 4.5))
        XCTAssertEqual(taking.media(at: 0), 4.5); XCTAssertEqual(taking.media(at: 0.5), 3); XCTAssertEqual(taking.time(of: 4.6) ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(taking.time(of: 3.5) ?? -1, 1, accuracy: 1e-9, "before the copy's start, inside the loop: in its first pass")
        XCTAssertNil(taking.time(of: 1), "before the loop and the copy's start")
        XCTAssertEqual(LoopTimeline(start: 3, end: 5, lead: 5)?.lead, 3, "taking over at B begins with a pass")
        XCTAssertNil(ABLoop.next(loop, at: 9, duration: 60))
        var taps = TapSeekAccumulator()
        _ = taps.tap(direction: 1, at: 0); _ = taps.tap(direction: 1, at: 0.3)
        XCTAssertEqual(taps.total, 20)
        XCTAssertEqual(SwipeSeek.moved(50, by: 500, width: 1000, duration: 60, rate: 1), 60)
        XCTAssertEqual(SwipeSeek.moved(50, by: -500, width: 1000, duration: 60, rate: 0.1), 47, accuracy: 0.0001)
    }

    func testResumeBookAndSmartRules() throws {
        var book = ResumeBook(), now = Date()
        XCTAssertFalse(book.record(key: "a.mp4", name: "a", position: 30, duration: 3000, now: now))
        XCTAssertTrue(book.record(key: "a.mp4", name: "a", position: 300, duration: 3000, now: now))
        book.relocate(from: "a.mp4", to: "b.mp4"); XCTAssertEqual(book.position(for: "b.mp4"), 300)
        now = now.addingTimeInterval(1)
        XCTAssertTrue(book.record(key: "b.mp4", name: "b", position: 2990, duration: 3000, now: now))
        XCTAssertNil(book.position(for: "b.mp4"))
        var rules = SmartRules(); rules.kinds = ["video"]; rules.folder = "Movies"; rules.sort = .name
        let items = [SmartCandidate(name: "B", kind: "video", ancestors: ["Movies"], modified: now, size: 1),
                     SmartCandidate(name: "A", kind: "video", ancestors: ["Movies", "Movies/Old"], modified: now, size: 1),
                     SmartCandidate(name: "C", kind: "audio", ancestors: ["Movies"], modified: now, size: 1)]
        XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: items, now: now, entropy: 0), [1, 0])
        rules.includeSubfolders = false
        XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: items, now: now, entropy: 0), [0])
        var list = FileAlbum(name: "Smart", rules: rules); try FileAlbum.validate([list], privateMode: false)
        list.entries = [PlaylistReference(path: "x.mp4")]
        XCTAssertThrowsError(try FileAlbum.validate([list], privateMode: false), "smart playlists have no fixed entries")
    }
}
