import Foundation
import XCTest
@testable import FileManagerCore

final class MPEGInfoTests: XCTestCase {
    /// Made with ffmpeg: twelve seconds of MPEG-2 (five busy, seven still) and eight of H.264, both 176 × 144 shown 16:9.
    private func fixture(_ name: String) throws -> Data {
        let url = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }.appendingPathComponent("Tests/Fixtures/WorkspaceMedia/" + name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no " + name) }
        return try Data(contentsOf: url)
    }
    private func probe(_ data: Data, timing: Bool = true) throws -> MPEGInfo? {
        try MPEGInfo.probe(size: UInt64(data.count), timing: timing) { data.subdata(in: Int($0)..<(Int($0) + $1)) }
    }
    private func patched(_ data: Data, _ info: MPEGInfo) -> Data {
        var data = data; data.withUnsafeMutableBytes { info.patch($0, at: 0) }; return data
    }
    /// The same recording with its clock `seconds` further on.
    private func moved(_ data: Data, by seconds: Double) throws -> Data {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(probe(data)?.cacheData)) as? [String: Any])
        fields["pieces"] = [["start": 0, "shift": Int(seconds * 90_000)]]
        let info = try XCTUnwrap(MPEGInfo(cached: JSONSerialization.data(withJSONObject: fields)))
        var data = data; data.withUnsafeMutableBytes { info.shift($0, at: 0, early: 0) }; return data
    }

    func testLengthAndShapeComeFromTheBytes() throws {
        let program = try XCTUnwrap(probe(fixture("clip-mpeg.mpg"))), transport = try XCTUnwrap(probe(fixture("clip-mpeg.ts")))
        XCTAssertEqual(program.kind, .program); XCTAssertEqual(try XCTUnwrap(program.seconds), 12, accuracy: 0.05)
        XCTAssertEqual(transport.kind, .transport); XCTAssertEqual(transport.packet, 188); XCTAssertEqual(transport.programs, 1)
        XCTAssertEqual(try XCTUnwrap(transport.seconds), 8, accuracy: 0.05)
        for info in [program, transport] {
            XCTAssertEqual(try XCTUnwrap(info.aspect), 16.0 / 9, accuracy: 0.01)
            XCTAssertEqual(info.width, 176); XCTAssertEqual(info.height, 144); XCTAssertFalse(info.joined)
        }
    }

    func testRecordingPacketsGarbageAndACutEnd() throws {
        let transport = try fixture("clip-mpeg.ts"), program = try fixture("clip-mpeg.mpg")
        var camera = Data()
        for at in stride(from: 0, to: transport.count, by: 188) { camera.append(contentsOf: [0, 1, 2, 3]); camera.append(transport[at..<(at + 188)]) }
        let info = try XCTUnwrap(probe(camera))
        XCTAssertEqual(info.packet, 192); XCTAssertEqual(info.sync, 4); XCTAssertEqual(try XCTUnwrap(info.seconds), 8, accuracy: 0.05)
        let dirty = Data(repeating: 0xA5, count: 3000) + program + Data(count: 90_000)
        XCTAssertEqual(try XCTUnwrap(probe(dirty)?.seconds), 12, accuracy: 0.05)
        let cut = try XCTUnwrap(probe(program.prefix(program.count * 2 / 3))?.seconds)
        XCTAssertGreaterThan(cut, 2); XCTAssertLessThan(cut, 12)
    }

    func testClocksThatStartLateOrWrapReadLikeOneFromZero() throws {
        for name in ["clip-mpeg.mpg", "clip-mpeg.ts"] {
            let plain = try fixture(name), info = try XCTUnwrap(probe(plain)), zero = patched(plain, info)
            for start in [36_000, 95_438.0] {
                let late = try moved(plain, by: start), found = try XCTUnwrap(probe(late))
                XCTAssertNotEqual(late, plain)
                XCTAssertEqual(try XCTUnwrap(found.seconds), try XCTUnwrap(info.seconds), accuracy: 0.001)
                XCTAssertEqual(found.pieces.count, 1); XCTAssertEqual(patched(late, found), zero, name)
            }
            // Any part, read on its own, comes out as in the whole.
            let margin = MPEGInfo.margin, late = try moved(plain, by: 500), found = try XCTUnwrap(probe(late)), whole = patched(late, found)
            for from in stride(from: 0, to: plain.count, by: 997) {
                let n = min(1 + from % 3000, plain.count - from), a = max(0, from - margin), b = min(plain.count, from + n + margin)
                var part = late.subdata(in: a..<b); part.withUnsafeMutableBytes { found.patch($0, at: UInt64(a)) }
                XCTAssertEqual(part.subdata(in: (from - a)..<(from - a + n)), whole.subdata(in: from..<(from + n)))
            }
        }
    }

    func testJoinedFilesGetOneClock() throws {
        for (name, length) in [("clip-mpeg.mpg", 12.0), ("clip-mpeg.ts", 8.0)] {
            let plain = try fixture(name)
            // Starting over, going on an hour later, and both.
            for parts in [[plain, plain], [plain, try moved(plain, by: 3600)], [try moved(plain, by: 90), plain, try moved(plain, by: 7200)]] {
                let file = parts.reduce(Data(), +), info = try XCTUnwrap(probe(file))
                XCTAssertEqual(info.pieces.count, parts.count, name); XCTAssertTrue(info.joined)
                XCTAssertEqual(try XCTUnwrap(info.seconds), length * Double(parts.count), accuracy: 0.3, name)
                for (n, piece) in info.pieces.enumerated() { XCTAssertEqual(Double(piece.start), Double(n * plain.count), accuracy: 600) }
                let again = try XCTUnwrap(probe(patched(file, info)))
                XCTAssertEqual(again.pieces.count, 1); XCTAssertEqual(try XCTUnwrap(again.seconds), try XCTUnwrap(info.seconds), accuracy: 0.1)
            }
        }
    }

    func testBareVideoIsCounted() throws {
        let header: [UInt8] = [0, 0, 1, 0xB3, 0x2D, 1, 0xE0, 0x34, 255, 255, 0xE0, 0], ext: [UInt8] = [0, 0, 1, 0xB5, 0x14, 0x82, 0, 1, 0, 0]
        func picture(_ structure: UInt8, _ flags: UInt8) -> Data { Data([0, 0, 1, 0, 0, 15, 255, 248, 0, 0, 1, 0xB5, 0x8F, 0xFF, 0xF0 | structure, flags, 0x80]) + Data(repeating: 0x55, count: 20_000) }
        var file = Data(header + ext)
        for _ in 0..<90 { file.append(picture(3, 0)) }
        let info = try XCTUnwrap(probe(file))
        XCTAssertEqual(info.kind, .elementary); XCTAssertEqual(try XCTUnwrap(info.seconds), 90 * 1001.0 / 30000, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(info.aspect), 16.0 / 9, accuracy: 0.0001); XCTAssertEqual(info.width, 720)
        XCTAssertTrue(info.pieces.isEmpty); XCTAssertEqual(patched(file, info), file)
        XCTAssertNil(try probe(file, timing: false)?.seconds)
        // Two fields make one picture; a repeated field makes it half as long again.
        XCTAssertEqual(try XCTUnwrap(probe(Data(header + ext) + picture(1, 0) + picture(2, 0) + picture(3, 2))?.seconds), 2.5 * 1001.0 / 30000, accuracy: 0.0001)
    }

    func testOtherFilesAreLeftAlone() throws {
        XCTAssertNil(try probe(fixture("clip-1.mp4")))
        for data in [Data(), Data(count: 15), Data(count: 200_000), Data("RIFF....AVI ".utf8) + Data([0, 0, 1, 0xBA]) + Data(count: 500), Data("MPEG in name only".utf8)] { XCTAssertNil(try probe(data)) }
        XCTAssertThrowsError(try MPEGInfo.probe(size: 1_000_000) { _, _ in Data() })
    }

    func testCacheRoundTripAndDamage() throws {
        let plain = try fixture("clip-mpeg.mpg"), info = try XCTUnwrap(probe(plain + plain)), data = try XCTUnwrap(info.cacheData)
        XCTAssertEqual(MPEGInfo(cached: data), info)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, value) in [("seconds", -1), ("aspect", 99), ("width", 0), ("packet", 188), ("kind", 7), ("kind", 1), ("pieces", [["start": 4, "shift": 0]]),
                             ("pieces", [["start": 0, "shift": 0], ["start": 0, "shift": 1]]), ("pieces", [["start": 0, "shift": 1 << 40]])] as [(String, Any)] {
            var damaged = fields; damaged[key] = value
            XCTAssertNil(MPEGInfo(cached: try JSONSerialization.data(withJSONObject: damaged)), key)
        }
        XCTAssertNil(MPEGInfo(cached: Data("[1,2,3,4]".utf8))); XCTAssertNil(MPEGInfo(cached: data.prefix(40)))
    }

    /// Damaged, cut and made-up files: no crash, and never more read than the budget allows.
    func testHostileBytes() throws {
        var seed: UInt64 = 0x5EED
        func random(_ below: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(max(1, below))) }
        func check(_ data: Data) throws {
            var read = 0
            let info = try MPEGInfo.probe(size: UInt64(data.count)) { read += $1; return data.subdata(in: Int($0)..<(Int($0) + $1)) }
            XCTAssertLessThan(read, 110 << 20)
            guard let info else { return }
            if let seconds = info.seconds { XCTAssertTrue(seconds.isFinite && seconds > 0) }
            XCTAssertEqual(patched(data, info).count, data.count)
            if let cache = info.cacheData, info.pieces.count < 200 { XCTAssertEqual(MPEGInfo(cached: cache), info) }
        }
        let sources = [try fixture("clip-mpeg.mpg"), try fixture("clip-mpeg.ts")]
        for round in 0..<120 {
            var data = sources[round % 2]
            for _ in 0..<(1 << random(11)) { data[random(data.count)] = UInt8(random(256)) }
            switch round % 5 {
            case 0: data = data.prefix(random(data.count))
            case 1: let from = random(data.count); data.removeSubrange(from..<min(data.count, from + random(9000)))
            case 2: data.insert(contentsOf: Data((0..<random(5000)).map { _ in UInt8(random(256)) }), at: random(data.count))
            default: break
            }
            try check(Data(data))
        }
        // Nothing but headers, whose clock jumps all the time.
        for transport in [false, true] {
            var data = Data()
            for _ in 0..<(transport ? 12_000 : 80_000) {
                let t = (0..<5).map { _ in UInt8(random(256)) }, pes = [0, 0, 1, 0xE0, 0, 8, 0x80, 0x80, 5, 0x21 | t[0] & 14, t[1], t[2] | 1, t[3], t[4] | 1]
                if transport { data.append(contentsOf: [0x47, 0x41, 0, 0x10] + pes + [UInt8](repeating: 0, count: 170)) }
                else { data.append(contentsOf: [0, 0, 1, 0xBA, 0x44 | t[1] & 0x3B, t[2], t[3] | 4, t[4], 4, 1, 0, 0, 3, 0xF8] + pes) }
            }
            try check(data)
        }
        for _ in 0..<40 { try check(Data((0..<random(100_000)).map { _ in [0, 0, 0, 1, 0x47, 0xBA, 0xE0, 0xB3, 255][random(9)] })) }
    }
}
