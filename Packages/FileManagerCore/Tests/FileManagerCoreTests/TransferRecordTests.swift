import XCTest
@testable import FileManagerCore

final class TransferRecordTests: XCTestCase {
    /// The system changes files of the library too (attributes, dates), and a read can be cancelled. The record of an
    /// unfinished download is written over either; an album or a setting only when its contents are still the same.
    func testChangedStampNeverStopsTheRecordOfADownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        func touch(_ url: URL, _ seconds: Double) throws { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path) }
        let id = UUID(), token = try await vault.metadataSession(), state = try await vault.incomingLocation(id, suffix: "state")
        for round in 0..<3 {
            let data = Data("round \(round)".utf8)
            try await vault.saveTransferState(id, data, session: token)
            try touch(state, Double(1_000 + round))
            let read = await vault.transferState(id, session: token); XCTAssertEqual(read, data)
            try touch(state, Double(2_000 + round))
        }
        // The file is gone, damaged, or another one lies there: what is in memory counts.
        try FileManager.default.removeItem(at: state); try await vault.saveTransferState(id, Data("round 2".utf8), session: token)
        try Data("damaged".utf8).write(to: state); try await vault.saveTransferState(id, Data("round 2".utf8), session: token)
        let restored = await vault.transferState(id, session: token); XCTAssertEqual(restored, Data("round 2".utf8))
        // A page whose reading was cancelled can be written afterwards.
        let part = "p" + String(repeating: "a", count: 64), page = Data("page".utf8)
        try await vault.saveDownloadPart(id, part: part, data: page, session: token)
        let reading = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await vault.readDownloadPart(id, part: part, session: token) }
        _ = try? await reading.value
        try touch(root.appendingPathComponent("Incoming/" + id.uuidString.lowercased() + "." + part), 3_000)
        try await vault.saveDownloadPart(id, part: part, data: Data("newer".utf8), session: token)
        let newer = try await vault.readDownloadPart(id, part: part, session: token); XCTAssertEqual(newer, Data("newer".utf8))
        // Settings: another attribute is fine, another file is refused.
        let settings = root.appendingPathComponent("downloads.dat")
        try await vault.saveDownloadSettings(Data("one".utf8), session: token)
        let first = try Data(contentsOf: settings)
        #if canImport(Darwin)
        XCTAssertEqual(chmod(settings.path, 0o600), 0); XCTAssertEqual(chmod(settings.path, 0o644), 0)
        #endif
        try await vault.saveDownloadSettings(Data("two".utf8), session: token)
        try first.write(to: settings); try touch(settings, 5_000)
        do { try await vault.saveDownloadSettings(Data("three".utf8), session: token); XCTFail("An outside version was overwritten") } catch { XCTAssertEqual(error as? FMError, .conflict) }
        XCTAssertNotEqual(FMError.conflict.errorDescription, FMError.nameTaken.errorDescription)
        await vault.lock()
    }

    func testLinksThatDifferOnlyInTheirSignature() throws {
        func same(_ a: String, _ b: String) throws -> Bool { DownloadPolicy.sameUnsigned(try XCTUnwrap(URL(string: a)), try XCTUnwrap(URL(string: b))) }
        XCTAssertTrue(try same("https://a.example/v/film.mp4?id=1&token=x&expires=5", "https://a.example/v/film.mp4?expires=9&id=1&token=y"))
        XCTAssertTrue(try same("https://a.example/film.mp4?X-Amz-Date=1&X-Amz-Signature=2", "https://A.example/film.mp4"))
        XCTAssertFalse(try same("https://a.example/film.mp4?id=1&token=x", "https://a.example/film.mp4?id=2&token=x"))
        XCTAssertFalse(try same("https://a.example/film.mp4?token=x", "https://a.example/other.mp4?token=y"))
        XCTAssertFalse(try same("https://a.example/film.mp4", "https://a.example/film.mp4"), "The same address is not a new signature")
        XCTAssertFalse(try same("https://a.example/?token=x", "https://a.example/?token=y"))
    }
}
