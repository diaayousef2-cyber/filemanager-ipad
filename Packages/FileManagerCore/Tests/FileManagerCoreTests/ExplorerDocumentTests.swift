import Foundation
import XCTest
@testable import FileManagerCore

final class ExplorerDocumentTests: XCTestCase {
    // Separate results by codec: a skipped runtime is not a pass for either codec.
    private func checkArchive(_ name: String, _ base64: String) throws {
        guard let runtime = SystemArchive.shared else { throw XCTSkip("Runtime libarchive is unavailable for " + name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("sample.tar." + name), output = folder.appendingPathComponent("unpacked")
        try XCTUnwrap(Data(base64Encoded: base64)).write(to: input)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let unpacker = ArchiveUnpacker(output: output)
        let codec = name == "lz4" ? "LZ4" : "Zstandard"
        do { try runtime.read(input, into: unpacker) }
        catch FMError.unsupported(let reason) where reason == "This archive is packed with " + codec + ", which this iPadOS cannot open." {
            // The runtime explicitly reports this optional codec absent. Generic
            // damaged-input, missing-symbol or decoder failures must fail the test.
            throw XCTSkip(name + " not available: " + reason)
        }
        XCTAssertEqual(unpacker.members.map(\.path), ["note.txt"])
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("note.txt")), Data("Third audit archive compatibility fixture\n".utf8))
    }
    func testActualLZ4FrameAndTarMemberBytes() throws { try checkArchive("lz4", "BCJNGGBAgqUAAACfbm90ZS50eHQAAQBIcTAwMDA2NDQIADwwMDAIAEQwMDUyFAAAAgCvADAwNzQ1MAAgMJQASAUCAH91c3RhcgAwbABSDwIAgP8bVGhpcmQgYXVkaXQgYXJjaGl2ZSBjb21wYXRpYmlsaXR5IGZpeHR1cmUKvQCADwIA/////////////////////////////////////////////////1BQAAAAAAAAAAAA") }
    func testActualZstandardFrameAndTarMemberBytes() throws { try checkArchive("zst", "KLUv/WAAJzUDAFKFEhmgpzkElhKRp1ccAqMl6Veh2E2alMwfjLsMV6RlbyrAxHWgAX0aCOtgQqg6m3hFLBGtKoBv8wd2xrMpiX13GNt2KYht39uN9FUICQCTLoAvCFBWvCE1ACQHGECrAY6Vy+AEjg==") }
    func testSpreadsheetPostersHaveABoundedUnicodeRowAndPreserveNextRow() {
        let wide = String(repeating: "🟢", count: 2_000), cells = String(repeating: "<c><v>12345678</v></c>", count: 3_000)
        let xml = Data(("<sheet><row><c><v>" + wide + "</v></c>" + cells + "</row><row><c><v>Next</v></c></row></sheet>").utf8)
        let result = OfficeText.lines(xml)
        XCTAssertEqual(result.count, 2); XCTAssertEqual(result.first, String(repeating: "🟢", count: 500))
        XCTAssertEqual(result.last, "Next"); XCTAssertTrue(OfficeText.lines(xml, limit: 0).isEmpty)
    }
    func testDamagedAlbumCopiesKeepEarlierBytesAndDoNotMultiplyOnReread() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("albums.json"), first = folder.appendingPathComponent("albums damaged.json")
        let earlier = Data("first unreadable catalog".utf8), later = Data("later unreadable catalog".utf8)
        try earlier.write(to: first); try later.write(to: live)
        let a = PublicPlaylistStore(url: live), b = PublicPlaylistStore(url: live)
        async let one = a.load(); async let two = b.load()
        _ = try await (one, two)
        XCTAssertEqual(try Data(contentsOf: first), earlier)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("albums damaged 2.json")), later)
        XCTAssertEqual(try Data(contentsOf: live), later)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("albums damaged 3.json").path))
    }
    func testListingDoesNotDropARealFileEndingInDSStore() throws {
        let unpacker = ArchiveUnpacker(output: nil)
        for path in [".DS_Store", "Photos/.DS_Store", "__MACOSX/Photos/Picture", "Photos/notes.DS_Store"] {
            XCTAssertFalse(try unpacker.begin(.init(path: path, size: 0, folder: false, ordinary: true)))
        }
        XCTAssertEqual(unpacker.members.map(\.path), ["Photos/notes.DS_Store"])
    }
}

