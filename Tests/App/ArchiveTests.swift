import XCTest
import LibArchive
@testable import FileManager

final class ArchiveTests: XCTestCase {
    func testArchiveParserSecurityBaseline() { XCTAssertGreaterThanOrEqual(LibArchive.versionNumber, 3_008_011) }
    func testStoredZIPExtractKeepsBothNamesAndRejectsTraversalAndCorruption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.zip"), output = root.appendingPathComponent("output")
        try zip([("folder/note.txt", Data("hello".utf8))]).write(to: input)
        try ArchiveEngine.extract(url: input, destination: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("folder/note.txt")), Data("hello".utf8))
        try zip([("../escape.txt", Data([1]))]).write(to: input)
        XCTAssertThrowsError(try ArchiveEngine.extract(url: input, destination: root.appendingPathComponent("rejected")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("rejected").path))
        // Two names that are one on this disk are both kept, "./" in front of names is dropped, and a Mac's extras stay out.
        let both = root.appendingPathComponent("both")
        try zip([("same.txt", Data([1])), ("SAME.TXT", Data([2])), ("./a/b.txt", Data([3])), ("__MACOSX/._same.txt", Data([4]))]).write(to: input)
        try ArchiveEngine.extract(url: input, destination: both)
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("same.txt")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("SAME (1).TXT")), Data([2]))
        XCTAssertEqual(try Data(contentsOf: both.appendingPathComponent("a/b.txt")), Data([3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: both.appendingPathComponent("__MACOSX").path))
        let file = OpenFile(entry: ExplorerEntry(id: "z", name: "input.zip", kind: .archive, size: 0, modified: Date()), url: input)
        XCTAssertEqual(try ArchiveEngine.contents(file)?.map(\.path), ["same.txt", "SAME.TXT", "./a/b.txt"])
        var corrupt = zip([("bad.txt", Data("hello".utf8))]); corrupt[30 + "bad.txt".utf8.count] ^= 1
        try corrupt.write(to: input)
        XCTAssertThrowsError(try ArchiveEngine.extract(url: input, destination: root.appendingPathComponent("corrupt")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("corrupt").path))
    }
    /// Minimal stored ZIP producer, independent of the extraction implementation.
    private func zip(_ entries: [(String, Data)]) -> Data {
        var body = Data(), central = Data()
        func u16(_ value: Int, _ data: inout Data) { var little = UInt16(value).littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32, _ data: inout Data) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func crc(_ data: Data) -> UInt32 { var value: UInt32 = 0xFFFFFFFF; for byte in data { value ^= UInt32(byte); for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xEDB88320) } }; return value ^ 0xFFFFFFFF }
        for (path, payload) in entries {
            let name = Data(path.utf8), offset = body.count, checksum = crc(payload)
            u32(0x04034b50, &body); u16(20, &body); u16(0x800, &body); u16(0, &body); u16(0, &body); u16(0, &body)
            u32(checksum, &body); u32(UInt32(payload.count), &body); u32(UInt32(payload.count), &body); u16(name.count, &body); u16(0, &body); body.append(name); body.append(payload)
            u32(0x02014b50, &central); u16(20, &central); u16(20, &central); u16(0x800, &central); u16(0, &central); u16(0, &central); u16(0, &central)
            u32(checksum, &central); u32(UInt32(payload.count), &central); u32(UInt32(payload.count), &central); u16(name.count, &central)
            for _ in 0..<4 { u16(0, &central) }; u32(0, &central); u32(UInt32(offset), &central); central.append(name)
        }
        let offset = body.count; body.append(central); u32(0x06054b50, &body); u16(0, &body); u16(0, &body); u16(entries.count, &body); u16(entries.count, &body); u32(UInt32(central.count), &body); u32(UInt32(offset), &body); u16(0, &body)
        return body
    }
}
