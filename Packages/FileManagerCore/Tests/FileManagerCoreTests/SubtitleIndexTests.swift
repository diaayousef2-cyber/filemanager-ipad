import Foundation
import XCTest
@testable import FileManagerCore

final class SubtitleIndexTests: XCTestCase {
    func testLongCueSurvivesThousandsOfExpiredOverlaysAndOneHourBoundary() {
        var cues = [SubtitleCue(start: 1, end: 8_000, text: "continuing line")]
        for i in 2..<3_000 { cues.append(.init(start: Double(i), end: Double(i) + 0.1, text: "brief")) }
        cues.append(.init(start: 3000, end: 3001, text: "first at time"))
        cues.append(.init(start: 3000, end: 3002, text: "second at time"))
        let track = SubtitleTrack(cues: cues)
        XCTAssertEqual(track.display(at: 3000).text, "continuing line\nfirst at time\nsecond at time")
        XCTAssertEqual(track.display(at: 3000).until, 3001)
        XCTAssertEqual(track.display(at: 3001).text, "continuing line\nsecond at time")
        XCTAssertEqual(track.display(at: 7200).text, "continuing line"); XCTAssertEqual(track.display(at: 7200).until, 8000)
        XCTAssertNil(track.text(at: 8000)); XCTAssertNil(track.text(at: -.infinity))
    }

    func testRandomSeeksMatchAnIndependentOverlapOracleAndValidityWindow() {
        var seed: UInt64 = 0x8767
        func rand(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1; return Int((seed >> 32) % UInt64(n)) }
        var input: [SubtitleCue] = []
        for i in 0..<2200 {
            let start = Double(rand(4500)), duration = Double(i % 97 == 0 ? 4000 : rand(8)+1)
            input.append(.init(start: start, end: start + duration, text: "cue-\(i)"))
        }
        let ordered = input.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        let track = SubtitleTrack(cues: input)
        for _ in 0..<900 {
            let t = Double(rand(15000)) / 2
            let live = ordered.filter { $0.start <= t && t < $0.end }
            let expected = live.isEmpty ? nil : live.map(\.text).joined(separator: "\n")
            let next = min(ordered.first { $0.start > t }?.start ?? .infinity, live.map(\.end).min() ?? .infinity)
            let display = track.display(at: t)
            XCTAssertEqual(display.text, expected); XCTAssertEqual(display.until, next)
        }
        let simple = SubtitleTrack(cues: [.init(start: 2, end: 3, text: "two"), .init(start: 4, end: 5, text: "four")])
        XCTAssertEqual(simple.display(at: 0).until, 2); XCTAssertEqual(simple.display(at: 3.1).until, 4)
    }

    func testOversubscribedOverlayIsBoundedAndNeverSplitsAUnicodeScalar() {
        let cues = (0..<900).map { SubtitleCue(start: 0, end: Double(1000 + $0), text: String(repeating: "💠", count: 30)) }
        let result = SubtitleTrack(cues: cues).display(at: 2)
        XCTAssertLessThanOrEqual(result.text?.utf8.count ?? 0, 16_384)
        XCTAssertEqual(result.text?.hasSuffix("…"), true)
        XCTAssertEqual(result.text?.contains("�"), false)
        XCTAssertEqual(result.until, 1000)
    }

    func testNewlineDenseInputAndMixedLineEndingsPreserveCues() throws {
        let text = "\u{feff}WEBVTT\r\n\r\n00:00:01.000 --> 00:00:02.000\r\nHello\r"
            + String(repeating: "\n", count: 1_000_000) + "00:00:02.000 --> 00:00:03.000\rWorld"
        let track = try SubtitleTrack.parse(text)
        XCTAssertEqual(track.cues.map(\.text), ["Hello","World"])
        XCTAssertEqual(track.text(at: 1.5), "Hello"); XCTAssertEqual(track.text(at: 2.5), "World")
    }

    func testTTMLTextBudgetAcrossSplitUnicodeAndBreaksAndInvalidDocument() {
        let passage = String(repeating: "a", count: 4094) + "🍋" + String(repeating: "z", count: 10_000)
        let xml = "<tt><body><p begin=\"1s\" end=\"2s\">" + passage + "<span>more</span><br/></p>"
            + "<p begin=\"2s\" end=\"3s\">AR<span>ab</span><br/>Last</p></body></tt>"
        let cues = SubtitleMerge.ttml(Data(xml.utf8))
        XCTAssertEqual(cues.count, 2); guard cues.count == 2 else { return }
        XCTAssertEqual(cues[0].text, String(repeating: "a", count: 4094))
        XCTAssertEqual(cues[1].text, "ARab\nLast")
        XCTAssertTrue(SubtitleMerge.ttml(Data((xml.dropLast(5)).utf8)).isEmpty)
        let copies = [SubtitleMerge.Cue(start: 1, end: 2, settings: "line:20%", text: "One"),
                      SubtitleMerge.Cue(start: 1, end: 2, settings: "line:80%", text: "One")]
        let doc = SubtitleMerge.document(copies)
        XCTAssertTrue(doc.contains("line:20%")); XCTAssertTrue(doc.contains("line:80%"))
    }
    func testShiftEpochBeforeBoundingAndRetainPositiveSubMillisecond() throws {
        let live = Data(#"<tt><body><p begin="1700000002.25s" end="1700000003s">Live</p></body></tt>"#.utf8)
        let shifted = try SubtitleMerge.checkedTTML(live, offset: -1_700_000_000)
        XCTAssertEqual(shifted.map(\.start), [2.25]); XCTAssertEqual(shifted.map(\.end), [3])
        let tiny = SubtitleMerge.document([.init(start: 0.0001, end: 0.0003, settings: "", text: "Brief")])
        XCTAssertTrue(tiny.contains("00:00:00.000 --> 00:00:00.001"))
        XCTAssertEqual(try SubtitleTrack.parse(tiny).cues.map(\.text), ["Brief"])
        let text = String(repeating: "a", count: 4096)
        func xml(_ value: String) -> Data { Data(("<tt><body><p begin=\"0s\" end=\"1s\">" + value + "</p></body></tt>").utf8) }
        XCTAssertEqual(try SubtitleMerge.checkedTTML(xml("<![CDATA[Clear & <kept>]]>"), offset: 0).first?.text, "Clear & <kept>")
        XCTAssertEqual(try SubtitleMerge.checkedTTML(xml(text), offset: 0).first?.text, text)
        XCTAssertNil(SubtitleMerge.standalone(xml(text + "<span>lost</span>"), automatic: false))
        XCTAssertEqual(SubtitleMerge.ttml(xml(text + "extra")).first?.text, text)
    }

}
