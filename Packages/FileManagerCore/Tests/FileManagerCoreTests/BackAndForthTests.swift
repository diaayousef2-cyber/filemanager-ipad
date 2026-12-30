import XCTest
@testable import FileManagerCore

/// Loops that go back and forth: the order of the pictures, both turns, and the windows a copy is made in.
final class BackAndForthTests: XCTestCase {
    private let tick = 1 / Double(LoopTimeline.timescale)

    /// The windows of a video with pictures at `times`, read as the app reads them; the copy's pictures in order.
    private func copy(_ times: [Double], from: Double, to: Double, fps: Double, room: Int) throws -> (pictures: BackwardPictures?, shown: [(time: Int64, at: Int64, lasts: Int64)], reads: Int) {
        var windows = try XCTUnwrap(BackwardWindows(from: from, to: to, fps: fps, room: room))
        let ticks = times.map(LoopTimeline.ticks)
        var shown: [(Int64, Int64, Int64)] = [], reads = 0
        while let window = windows.next {
            let all = ticks.filter { window.contains($0) }, kept = Array(all.suffix(room))
            reads += 1
            guard reads < 100_000 else {
                XCTFail("Backward reading windows did not terminate")
                return (nil, shown, reads)
            }
            for place in windows.took(kept, dropped: kept.count < all.count) { shown.append((kept[place.picture], place.at, place.lasts)) }
        }
        let read = ticks.filter { $0 >= LoopTimeline.ticks(from) && $0 < LoopTimeline.ticks(to) }
        XCTAssertEqual(windows.length, (read.last ?? 0) - (read.first ?? 0))
        return (windows.pictures, shown, reads)
    }

    /// The numbers of the pictures a timeline shows from its beginning, one for each time a new one comes up.
    private func order(_ times: [Double], end: Double, rounds: Int) throws -> [Int] {
        let copy = try XCTUnwrap(copy(times, from: 0, to: end, fps: 10, room: 4).pictures)
        let line = try XCTUnwrap(LoopTimeline(start: 0, end: end, back: copy.stretch(0, end)))
        var result: [Int] = [], time = 0.0
        let until = line.leadIn + Double(rounds) * (line.length + line.backLength)
        // (The sum of the steps may end a hair before the turn.)
        while time < until - 0.005 {
            let media = line.media(at: time), picture = times.lastIndex { $0 <= media + tick } ?? 0
            if result.last != picture || (times.count == 1 && line.pass(at: time) == result.count) { result.append(picture) }
            time += 0.01
        }
        return result
    }

    func testOrderOfPicturesAtBothTurns() throws {
        XCTAssertEqual(try order([0], end: 0.3, rounds: 1), [0, 0], "one picture stays")
        XCTAssertEqual(try order([0, 0.2], end: 0.4, rounds: 2), [0, 1, 0, 1, 0, 1], "two take turns, as forward")
        XCTAssertEqual(try order([0, 0.1, 0.2], end: 0.3, rounds: 2), [0, 1, 2, 1, 0, 1, 2, 1, 0, 1, 2])
        XCTAssertEqual(try order([0, 0.1, 0.2, 0.3, 0.4], end: 0.5, rounds: 1), [0, 1, 2, 3, 4, 3, 2, 1, 0, 1, 2, 3, 4])
        XCTAssertEqual(try order([0, 0.05, 0.31, 0.33, 0.8], end: 0.9, rounds: 1), [0, 1, 2, 3, 4, 3, 2, 1, 0, 1, 2, 3, 4], "odd times")
        XCTAssertNil(try copy([0], from: 0, to: 1, fps: 10, room: 4).pictures?.stretch(0, 1))
        XCTAssertNil(try copy([0, 0.5], from: 0, to: 1, fps: 10, room: 4).pictures?.stretch(0, 1))
        XCTAssertNil(try copy([], from: 0, to: 1, fps: 10, room: 4).pictures, "no picture at all")
    }

    /// Every picture once, in falling order, without a gap and as long as it lasts forward; however small the
    /// windows and however uneven the times.
    func testCopyHoldsEveryPictureOnceInWindowsOfAnySize() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var time = Double.random(in: 0...3, using: &random), times: [Double] = []
            for _ in 0..<Int.random(in: 1...120, using: &random) {
                times.append((time * 90_000).rounded() / 90_000)
                time += Bool.random(using: &random) ? 1.0 / 30 : Double.random(in: 0.002...0.9, using: &random)
            }
            let room = Int.random(in: 1...40, using: &random)
            let made = try copy(times, from: 0, to: time, fps: [1, 24, 30, 240].randomElement(using: &random)!, room: room)
            XCTAssertEqual(made.shown.map(\.time), times.dropLast().reversed().map(LoopTimeline.ticks), "all but the last, falling")
            var at: Int64 = 0
            for (index, picture) in made.shown.enumerated() {
                XCTAssertEqual(picture.at, at, "no gap"); at += picture.lasts
                let place = times.count - 2 - index
                XCTAssertEqual(picture.lasts, LoopTimeline.ticks(times[place + 1]) - LoopTimeline.ticks(times[place]), "it keeps its time")
            }
        }
    }

    func testStretchForPartsOfTheCopy() throws {
        let times = (0..<300).map { Double($0) * 1001 / 30_000 }, frame = 1001.0 / 30_000
        let pictures = try XCTUnwrap(copy(times, from: 1, to: 9, fps: 29.97, room: 32).pictures)
        let first = try XCTUnwrap(times.first { $0 >= 1 }), last = try XCTUnwrap(times.last { $0 < 9 })
        XCTAssertTrue(pictures.covers(1, 9)); XCTAssertTrue(pictures.covers(2, 3)); XCTAssertFalse(pictures.covers(0.5, 3)); XCTAssertNil(pictures.stretch(0.5, 3))
        // A and B in the middle of a picture: that picture is an end, shown once at the turn.
        let a = times[60] + frame / 2, b = times[120] + frame / 2, part = try XCTUnwrap(pictures.stretch(a, b))
        XCTAssertEqual(part.lowerBound, times[61], accuracy: tick); XCTAssertEqual(part.upperBound, times[120], accuracy: tick)
        XCTAssertEqual(pictures.place(of: part.upperBound), last - times[120], accuracy: 3 * tick)
        // Exactly on pictures, and a hair beside them.
        for hair in [0, 0.0004, -0.0004] {
            let exact = try XCTUnwrap(pictures.stretch(times[60] + hair, times[120] + hair))
            XCTAssertEqual(exact.lowerBound, times[61], accuracy: tick); XCTAssertEqual(exact.upperBound, times[119], accuracy: tick)
        }
        XCTAssertGreaterThan(try XCTUnwrap(pictures.stretch(1, 9)).lowerBound, 1)
        XCTAssertNil(pictures.stretch(times[60], times[62]), "two pictures")
        XCTAssertNotNil(pictures.stretch(times[60], times[63]), "three pictures")
        XCTAssertGreaterThan(first, 1)
        XCTAssertNil(pictures.stretch(.nan, 3)); XCTAssertNil(pictures.stretch(3, .infinity))
    }

    func testTimelineMapsBothWays() throws {
        // Ten pictures a second, A at 2, B at 4: back from 3.9 to 2.1.
        let line = try XCTUnwrap(LoopTimeline(start: 2, end: 4, lead: 1, back: 2.1...3.9))
        XCTAssertEqual(line.leadIn, 3); XCTAssertEqual(line.length, 2); XCTAssertEqual(line.backLength, 1.8, accuracy: 1e-9)
        XCTAssertEqual(line.media(at: 2.5), 3.5, accuracy: 1e-9); XCTAssertFalse(line.goesBack(at: 2.5))
        XCTAssertEqual(line.media(at: 3), 3.9, accuracy: 2 * LoopTimeline.inside, "the picture before the last one follows it")
        XCTAssertLessThan(line.media(at: 3), 3.9); XCTAssertTrue(line.goesBack(at: 3))
        XCTAssertEqual(line.media(at: 4), 2.9, accuracy: 2 * LoopTimeline.inside)
        XCTAssertEqual(line.media(at: 4.8), 2, accuracy: 1e-6, "then the first one"); XCTAssertFalse(line.goesBack(at: 4.8))
        XCTAssertEqual([2.9, 3, 4.79, 4.8, 6.79, 6.8].map(line.pass), [0, 1, 1, 2, 2, 3], "both turns count")
        // Seeks always land on a way forward.
        XCTAssertEqual(line.time(of: 3.5), 2.5); XCTAssertNil(line.time(of: 4)); XCTAssertNil(line.time(of: 0.5))
        let late = try XCTUnwrap(LoopTimeline(start: 2, end: 4, lead: 3, back: 2.1...3.9)), time = try XCTUnwrap(late.time(of: 2.5))
        XCTAssertEqual(late.media(at: time), 2.5, accuracy: 1e-6); XCTAssertFalse(late.goesBack(at: time))
        // The stretches meet, and none crosses a turn.
        XCTAssertEqual(line.segment(at: 1), 0...3); XCTAssertEqual(line.segment(at: 3).upperBound, line.segment(at: 4.8).lowerBound)
        XCTAssertEqual(line.segment(at: line.total).upperBound, line.total)
        // It ends with a way back: the next timeline begins at A.
        XCTAssertTrue(line.goesBack(at: line.total - 0.01)); XCTAssertEqual(line.media(at: line.total), 2, accuracy: 1e-6)
        XCTAssertEqual(line.total, line.leadIn + Double(line.repeats) * (line.length + line.backLength) + line.backLength, accuracy: 1e-6)
        XCTAssertNil(LoopTimeline(start: 2, end: 4, back: 1...3.9)?.back, "a way back outside the loop is none")
    }

    func testPlanFitsTheRoom() throws {
        let megabyte = 1_048_576, room = 512 * megabyte
        let short = try XCTUnwrap(BackwardPlan(seconds: 10, width: 3840, height: 2160, fps: 30, room: room))
        XCTAssertEqual(short.width, 3840); XCTAssertEqual(short.height, 2160); XCTAssertLessThan(short.bytes, 60 * megabyte)
        let minutes = try XCTUnwrap(BackwardPlan(seconds: 180, width: 3840, height: 2160, fps: 30, room: room))
        XCTAssertEqual(minutes.height, 2160, "a few minutes of 4K keep their size"); XCTAssertLessThanOrEqual(minutes.bytes, room)
        let long = try XCTUnwrap(BackwardPlan(seconds: 900, width: 3840, height: 2160, fps: 30, room: room))
        XCTAssertLessThan(long.height, 2160); XCTAssertGreaterThanOrEqual(long.height, 720)
        XCTAssertEqual(Double(long.width) / Double(long.height), 16.0 / 9, accuracy: 0.01)
        XCTAssertNil(BackwardPlan(seconds: 7200, width: 3840, height: 2160, fps: 24, room: room), "a film")
        let limit = BackwardPlan.longest(width: 1920, height: 1080, fps: 60, room: room)
        XCTAssertNotNil(BackwardPlan(seconds: limit * 0.99, width: 1920, height: 1080, fps: 60, room: room))
        XCTAssertNil(BackwardPlan(seconds: limit * 1.01, width: 1920, height: 1080, fps: 60, room: room))
        XCTAssertEqual(BackwardPlan(seconds: 2, width: 95, height: 63, fps: 12, room: room)?.width, 96, "even sides")
        XCTAssertNil(BackwardPlan(seconds: .nan, width: 1920, height: 1080, fps: 30, room: room)); XCTAssertNil(BackwardPlan(seconds: 1, width: 0, height: 0, fps: 30, room: room))
        XCTAssertNil(BackwardPlan(seconds: 1, width: 1920, height: 1080, fps: 30, room: 0), "no room now")
    }

    /// New choices beside the old ones: what was stored before reads as it did.
    func testStoredChoicesStayReadable() throws {
        XCTAssertEqual(PlaybackRepeat(rawValue: "one"), .one); XCTAssertEqual(PlaylistMode(rawValue: "repeatOne")?.repeatMode, .one)
        XCTAssertEqual(PlaylistMode.allCases.map(\.repeatMode), [.off, .all, .one, .backAndForth, .all])
        let old = Data(#"{"seconds":3,"rate":1,"repeatMode":"one","shuffle":false,"playNext":false,"usingVLC":false,"playing":true,"edits":\#(String(decoding: try JSONEncoder().encode(VideoEdits()), as: UTF8.self))}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(PictureGroupPlayback.self, from: old).repeatMode, .one)
        var state = PictureGroupPlayback(); state.repeatMode = .backAndForth
        XCTAssertEqual(try JSONDecoder().decode(PictureGroupPlayback.self, from: JSONEncoder().encode(state)), state)
        XCTAssertEqual(PlaybackNavigator.next(current: 1, count: 3, direction: 1, automatic: true, repeatMode: .backAndForth, shuffle: true, entropy: 5), 1, "it stays on its item")
    }
}
