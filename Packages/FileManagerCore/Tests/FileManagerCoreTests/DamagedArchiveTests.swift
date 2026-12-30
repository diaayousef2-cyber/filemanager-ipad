import XCTest
@testable import FileManagerCore

/// What can be saved of a damaged archive, and what it is called.
final class DamagedArchiveTests: XCTestCase {
    func testKnownAndStreamingMembersShareOneLogicalExpansionBudget() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let sink = ArchiveUnpacker(output: root, expansionLimit: 12)
        func begin(_ name: String, _ size: Int64?) throws -> Bool {
            try sink.begin(ArchiveItem(path: name, size: size, folder: false, ordinary: true))
        }
        XCTAssertTrue(try begin("declared", 4))
        try sink.write(Data([1, 2, 3, 4]), at: 0); try sink.finish()
        XCTAssertTrue(try begin("stream", nil))
        try sink.write(Data([5]), at: 2); try sink.write(Data([6, 7]), at: 3); try sink.finish()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("stream")), Data([0, 0, 5, 6, 7]))
        // Four more declared bytes will not fit; refusing them must not consume the final three.
        XCTAssertThrowsError(try begin("does-not-fit", 4)) { XCTAssertEqual($0 as? FMError, .tooLarge) }
        XCTAssertTrue(try begin("last", nil))
        XCTAssertThrowsError(try sink.write(Data([8]), at: 3)) { XCTAssertEqual($0 as? FMError, .tooLarge) }
        try sink.write(Data([8, 9, 10]), at: 0); try sink.finish()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("last")), Data([8, 9, 10]))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("does-not-fit").path))
    }
    private struct Numbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state &+= 0x9E37_79B9_7F4A_7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return z ^ (z >> 31) }
    }
    func testWhatIsMissingShowsInTheName() throws {
        XCTAssertEqual(ArchiveUnpacker.incomplete("film.mp4", folder: false), "film (incomplete).mp4")
        XCTAssertEqual(ArchiveUnpacker.incomplete("Trip 1.2", folder: true), "Trip 1.2 (incomplete)")
        for name in [String(repeating: "a", count: 251) + ".txt", String(repeating: "\u{0628}", count: 125) + ".pdf", String(repeating: "b", count: 255), "a." + String(repeating: "c", count: 200)] {
            for folder in [false, true] {
                let marked = ArchiveUnpacker.incomplete(name, folder: folder)
                XCTAssertTrue(marked.contains("(incomplete)"), marked); XCTAssertNoThrow(try PathPolicy.filename(marked)); XCTAssertLessThanOrEqual(marked.utf8.count, 245)
            }
        }
    }
    func testOnlyDamageIsCalledDamage() {
        struct Other: Error {}
        for error in [FMError.invalidData, FMError.unsupported("ZIP bad CRC"), Other()] as [Error] { XCTAssertTrue(ArchiveUnpacker.isDamage(error), "\(error)") }
        for error in [CancellationError(), ArchiveUnpacker.protected, FMError.locked, FMError.tooLarge, FMError.unsupported("This archive is packed with LZMA, which this iPadOS cannot open."),
                      CocoaError(.fileWriteOutOfSpace), POSIXError(.ENOSPC)] as [Error] { XCTAssertFalse(ArchiveUnpacker.isDamage(error), "\(error)") }
    }

    /// A ZIP with stored files, made by hand so that any byte of it can be broken.
    private func zip(_ files: [(String, Data)]) -> (data: Data, starts: [Int]) {
        var out = Data(), directory = Data(), starts: [Int] = []
        func add(_ value: Int, _ bytes: Int, to data: inout Data) { for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) } }
        func crc(_ data: Data) -> Int {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in data { crc ^= UInt32(byte); for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 } }
            return Int(~crc)
        }
        for (name, data) in files {
            let place = out.count, sum = crc(data)
            add(0x0403_4b50, 4, to: &out); for value in [20, 0, 0, 0, 0] { add(value, 2, to: &out) }
            add(sum, 4, to: &out); add(data.count, 4, to: &out); add(data.count, 4, to: &out); add(name.utf8.count, 2, to: &out); add(0, 2, to: &out); out += Data(name.utf8)
            starts.append(out.count); out += data
            add(0x0201_4b50, 4, to: &directory); for value in [20, 20, 0, 0, 0, 0] { add(value, 2, to: &directory) }
            add(sum, 4, to: &directory); add(data.count, 4, to: &directory); add(data.count, 4, to: &directory); add(name.utf8.count, 2, to: &directory)
            for (value, bytes) in [(0, 2), (0, 2), (0, 2), (0, 2), (0x81A4 << 16, 4), (place, 4)] { add(value, bytes, to: &directory) }
            directory += Data(name.utf8)
        }
        let start = out.count
        out += directory; add(0x0605_4b50, 4, to: &out); for value in [0, 0, files.count, files.count] { add(value, 2, to: &out) }
        add(directory.count, 4, to: &out); add(start, 4, to: &out); add(0, 2, to: &out)
        return (out, starts)
    }
    func testSavesWhatCanBeReadOfADamagedArchive() throws {
        guard let system = SystemArchive.shared else { throw XCTSkip("no such library on this system") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Salvage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<3).map { index in ("folder/file \(index).txt", Data((0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* (index + 3)) })) }
        let whole = zip(files)
        func save(_ data: Data, _ name: String) throws -> (ArchiveUnpacker, URL) {
            let url = root.appendingPathComponent(name + ".zip"), output = root.appendingPathComponent(name)
            try data.write(to: url); try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let unpacker = ArchiveUnpacker(output: output)
            try system.read(url, into: unpacker, salvaging: true)
            return (unpacker, output)
        }
        let (good, _) = try save(whole.data, "good")
        XCTAssertFalse(good.broken); XCTAssertEqual(good.members.count, 3); XCTAssertEqual(good.damaged, [])
        // The download stopped in the middle of the second file.
        let cut = whole.data.prefix(whole.starts[1] + 10_000)
        let short = root.appendingPathComponent("short.zip"); try Data(cut).write(to: short)
        XCTAssertThrowsError(try system.read(short, into: ArchiveUnpacker(output: nil)))
        let (half, place) = try save(Data(cut), "half")
        XCTAssertTrue(half.broken)
        XCTAssertEqual(try Data(contentsOf: place.appendingPathComponent(files[0].0)), files[0].1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.appendingPathComponent(files[1].0).path), "half a file never looks like a whole one")
        for name in half.damaged { print("FILES saved in part:", name) }
        // One wrong byte in the second file: the third is still there.
        var bitten = whole.data; bitten[whole.starts[1] + 500] ^= 0x40
        let url = root.appendingPathComponent("bitten-strict.zip"); try bitten.write(to: url)
        let strict = root.appendingPathComponent("strict"); try FileManager.default.createDirectory(at: strict, withIntermediateDirectories: true)
        XCTAssertThrowsError(try system.read(url, into: ArchiveUnpacker(output: strict)), "a wrong checksum is damage")
        let (one, other) = try save(bitten, "bitten")
        XCTAssertEqual(one.damaged, ["folder/file 1 (incomplete).txt"])
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent(files[2].0)), files[2].1)
        // Nothing of an archive at all.
        let (none, _) = try save(Data(count: 30_000), "zeros")
        XCTAssertTrue(none.members.isEmpty)
        // Any damage anywhere: no crash, and what has its own name is whole.
        var random = Numbers(state: 21)
        for round in 0..<60 {
            var data = whole.data
            for _ in 0..<Int.random(in: 1...6, using: &random) { data[Int.random(in: 0..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            if Bool.random(using: &random) { data = Data(data.prefix(Int.random(in: 1...data.count, using: &random))) }
            guard let (unpacker, output) = try? save(data, "fuzz \(round)") else { continue }
            for (name, wanted) in files where unpacker.members.contains(where: { $0.path == name }) && !unpacker.broken { XCTAssertEqual(try? Data(contentsOf: output.appendingPathComponent(name)), wanted, "round \(round)") }
        }
    }
}
