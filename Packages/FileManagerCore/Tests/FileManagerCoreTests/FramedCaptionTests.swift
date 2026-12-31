import Foundation
import XCTest
@testable import FileManagerCore

final class FramedCaptionTests: XCTestCase {
    private func header(_ data: Data, region: UInt32) -> Data {
        var out = BoxWriter(); out.u32(UInt32(data.count)); out.u32(region); out.bytes(data); return out.data
    }
    private func initialization(_ codec: String) -> Data {
        let mdhd = BoxWriter.full("mdhd") { $0.zeros(8); $0.u32(1000); $0.u32(0); $0.u16(0) }
        let hdlr = BoxWriter.full("hdlr") { $0.u32(0); $0.fourCC("subt") }
        let entry = BoxWriter.box(codec) {
            $0.zeros(6); $0.u16(1)
            if codec == "wvtt" { $0.bytes(BoxWriter.box("vttC", Data("WEBVTT".utf8))) }
            else { $0.bytes(Data("http://www.w3.org/ns/ttml\0\0\0".utf8)) }
        }
        let table = BoxWriter.box("minf", BoxWriter.box("stbl", BoxWriter.full("stsd") { $0.u32(1); $0.bytes(entry) }))
        let trak = BoxWriter.full("tkhd") { $0.zeros(8); $0.u32(7); $0.zeros(68) } + BoxWriter.box("mdia", mdhd + hdlr + table)
        return BoxWriter.box("moov", BoxWriter.box("trak", trak))
    }
    private func fragment(_ payload: Data, dts: UInt32, duration: UInt32, cts: Int32 = 0) -> Data {
        let head = BoxWriter.full("tfhd", flags: 0x020018) { $0.u32(7); $0.u32(duration); $0.u32(UInt32(payload.count)) }
        let time = BoxWriter.full("tfdt") { $0.u32(dts) }
        let samples = BoxWriter.full("trun", version: 1, flags: 0x800) { $0.u32(1); $0.i32(cts) }
        return BoxWriter.box("moof", BoxWriter.box("traf", head + time + samples)) + BoxWriter.box("mdat", payload)
    }
    private func vttc(_ line: String, _ settings: String = "") -> Data {
        BoxWriter.box("vttc", BoxWriter.box("payl", Data(line.utf8)) + BoxWriter.box("sttg", Data(settings.utf8)))
    }
    func testSeparateInitAndMediaCarryBindingAcrossRecordsAndUseTheSamplesRegion() throws {
        let formatted = header(initialization("wvtt"), region: 0)
            + header(fragment(vttc("First", "line:20%"), dts: 1000, duration: 500, cts: 250), region: 0)
            + header(fragment(vttc("Second"), dts: 5000, duration: 700), region: 9)
            + header(fragment(BoxWriter.box("vtte", Data()), dts: 5700, duration: 300), region: 9)
        let doc = try XCTUnwrap(FramedCaptions.document(DataByteSource(formatted), hls: false, shifts: [0: 0, 9: -2]))
        XCTAssertTrue(doc.contains("00:00:01.250 --> 00:00:01.750 line:20%\nFirst"))
        XCTAssertTrue(doc.contains("00:00:03.000 --> 00:00:03.700\nSecond"))
        XCTAssertEqual(try SubtitleTrack.parse(doc).cues.map(\.text), ["First", "Second"])
    }
    func testChangedDescriptionDecodesTTMLWithoutAddingTheSampleStartTwice() throws {
        let payload = Data("<tt><body><p begin=\"8s\" end=\"9s\">TTML after switch</p></body></tt>".utf8)
        let formatted = header(initialization("wvtt"), region: 0)
            + header(fragment(vttc("VTT"), dts: 0, duration: 1000), region: 0)
            + header(initialization("stpp"), region: 1)
            + header(fragment(payload, dts: 8000, duration: 1000), region: 1)
        let doc = try XCTUnwrap(FramedCaptions.document(DataByteSource(formatted), hls: false, shifts: [1: -5]))
        XCTAssertTrue(doc.contains("00:00:03.000 --> 00:00:04.000\nTTML after switch"))
        XCTAssertEqual(try SubtitleTrack.parse(doc).cues.map(\.text), ["VTT","TTML after switch"])
    }
    func testExistingClearHLSFixtureAndMixedTextFollowingFragment() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/Streams/a10/master/subs/s000.vtt"))
        let direct = SubtitleMerge.document(SubtitleMerge.webVTT([(String(decoding: fixture, as: UTF8.self), 7)], shifts: [7: 2], mapped: true))
        XCTAssertEqual(try FramedCaptions.document(DataByteSource(header(fixture, region: 7)), hls: true, shifts: [7: 2]), direct)
        let inline = header(initialization("wvtt"), region: 0) + header(fragment(vttc("Packed"), dts: 200, duration: 300), region: 0)
        let plain = Data("WEBVTT\n\n00:00:02.000 --> 00:00:03.000\nStandalone\n".utf8)
        let doc = try XCTUnwrap(FramedCaptions.document(DataByteSource(inline + header(plain, region: 1)), hls: false, shifts: [1: 3]))
        XCTAssertEqual(try SubtitleTrack.parse(doc).cues.map(\.text), ["Packed", "Standalone"])
        XCTAssertTrue(doc.contains("00:00:05.000 --> 00:00:06.000"))
    }
    func testCutRecordOrMalformedTTMLCannotPublishOnlyEarlierCues() throws {
        let previous = header(Data("WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nGood\n".utf8), region: 0)
        let next = header(Data("<tt><body><p begin=\"3s\">finishes</p>".utf8), region: 0)
        XCTAssertThrowsError(try FramedCaptions.document(DataByteSource(previous + next), hls: false, shifts: [:]))
        XCTAssertThrowsError(try FramedCaptions.document(DataByteSource(previous + next.dropLast(3)), hls: false, shifts: [:]))
    }
    func testCompletedEmptySelectionVersusUnrecognizedAfterGoodOutput() throws {
        let empty = header(Data("WEBVTT\n\nNOTE nothing here\n00:00:01.000 --> 00:00:02.000\nDo not render a comment\n".utf8), region: 0)
        XCTAssertEqual(try FramedCaptions.document(DataByteSource(empty), hls: true, shifts: [:]), "WEBVTT\n\n")
        let initOnly = header(initialization("wvtt"), region: 0)
        let validEmpty = initOnly + header(fragment(BoxWriter.box("vtte", Data()), dts: 1000, duration: 100), region: 0)
        XCTAssertEqual(try FramedCaptions.document(DataByteSource(validEmpty), hls: false, shifts: [:]), "WEBVTT\n\n")
        XCTAssertThrowsError(try FramedCaptions.document(DataByteSource(initOnly), hls: false, shifts: [:]))
        XCTAssertThrowsError(try FramedCaptions.document(DataByteSource(empty + header(Data("not a subtitle at all".utf8), region: 0)), hls: true, shifts: [:]))
        let missingPayload = BoxWriter.box("vttc", BoxWriter.box("sttg", Data("line:30%".utf8)))
        for malformed in [missingPayload, Data([0xff]), BoxWriter.box("free", Data()), BoxWriter.box("vtte", Data([0]))] {
            let group = validEmpty + header(fragment(malformed, dts: 1200, duration: 100), region: 0)
            XCTAssertThrowsError(try FramedCaptions.document(DataByteSource(group), hls: false, shifts: [:]))
        }
        XCTAssertNil(try FramedCaptions.document(DataByteSource(Data()), hls: false, shifts: [:]))
    }

    func testUTF16TTMLUsesTheXMLReaderForStandaloneAndFramedCaptions() throws {
        let xml = "<tt><body><p begin=\"2s\" end=\"3s\">ملك 🍋</p></body></tt>"
        for (encoding, bom) in [(String.Encoding.utf16LittleEndian, Data([0xff, 0xfe])),
                                (String.Encoding.utf16BigEndian, Data([0xfe, 0xff]))] {
            let bytes = bom + (try XCTUnwrap(xml.data(using: encoding)))
            let standalone = try XCTUnwrap(SubtitleMerge.standalone(bytes, automatic: false))
            XCTAssertTrue(standalone.contains("00:00:02.000 --> 00:00:03.000\nملك 🍋"))
            let framed = try XCTUnwrap(FramedCaptions.document(DataByteSource(header(bytes, region: 3)), hls: false, shifts: [3: 4]))
            XCTAssertTrue(framed.contains("00:00:06.000 --> 00:00:07.000\nملك 🍋"))
        }
    }

    func testSRTUTF16AndMalformedLaterBlockAreNotSilentlyReplaced() throws {
        let input = "1\r\n00:00:01,000 --> 00:00:02,000\r\nملك 🍋\r\n"
        let utf16 = Data([0xff,0xfe]) + (try XCTUnwrap(input.data(using: .utf16LittleEndian)))
        let doc = try XCTUnwrap(SubtitleMerge.standalone(utf16, automatic: false))
        XCTAssertEqual(try SubtitleTrack.parse(doc).cues.map(\.text), ["ملك 🍋"])
        XCTAssertNil(SubtitleMerge.standalone(Data((input + "\n2\ninvalid --> 00:00:03\nlost").utf8), automatic: false))
        var broken = Data(input.utf8); broken.append(0xff)
        XCTAssertNil(SubtitleMerge.standalone(broken, automatic: false))
        let invalidMap = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000\n\n00:00:01 --> 00:00:02\nMapped\n"
        XCTAssertNil(SubtitleMerge.standalone(Data(invalidMap.utf8), automatic: false))
    }

}
