import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import FileManagerCore

final class RecoveryInteropTests: XCTestCase {
    /// The fixture was written by Tests/Recovery/recovery_v2_fixture.py from the format
    /// document alone: snapshot, journal (a rename after an add), second library. Its
    /// passcode is 2468; the second library's is 8024.

    func testIndependentPythonBackupRestoresWithPasscode() async throws {
        let source = try XCTUnwrap(Bundle.module.resourceURL).appendingPathComponent("Fixtures/RecoveryInterop")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        let report = try await vault.restore(from: source, passcode: "2468")
        XCTAssertEqual(report.files, 3); XCTAssertFalse(report.incomplete)
        let files = try await vault.allFiles(); XCTAssertEqual(files.count, 3)
        let text = try XCTUnwrap(files.first { $0.name == "hello-猫.txt" })
        XCTAssertNotEqual(text.id, text.storageID)
        let reader = try await vault.reader(for: text.id)
        XCTAssertEqual(try reader.all(limit: 4096), Data("Independent v2 fixture for Swift interop.\n".utf8))
        await vault.release(reader)
        let later = try XCTUnwrap(files.first { $0.name == "Later.txt" }, "journal rename replayed")
        let laterReader = try await vault.reader(for: later.id)
        XCTAssertEqual(try laterReader.all(limit: 4096), Data("added through the journal\n".utf8)); await vault.release(laterReader)
        let folders = try await vault.folders()
        XCTAssertEqual(folders.map(\.name), ["Interop"])
        // The second library comes along with its own passcode.
        await vault.lock()
        try await vault.unlock(passcode: "8024")
        let second = try await vault.allFiles(); XCTAssertEqual(second.map(\.name), ["groceries.txt"])
        await vault.lock()
    }
    /// CI publishes a real Swift-written backup for the independent Windows reader.
    func testProduceNativeRecoveryBackup() async throws {
        guard let path = ProcessInfo.processInfo.environment["FM_RECOVERY_FIXTURE_PATH"] else { throw XCTSkip("Set FM_RECOVERY_FIXTURE_PATH to export the native interoperability fixture") }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let vault = VaultStore(root: root.appendingPathComponent("Index"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        try await vault.createFolder(name: "Empty folder", parent: nil)
        try await vault.createFolder(name: "Café", parent: nil)
        let folders = try await vault.list(parent: nil)
        let parent = try XCTUnwrap(folders.first { $0.name == "Café" }?.id)
        var data = Data(repeating: 0x17, count: CryptoReader.chunkSize)
        data.append(Data(repeating: 0xA5, count: CryptoReader.chunkSize)); data.append(Data("final partial record".utf8))
        try await vault.importData(data, name: "video?.mp4", parent: parent)
        try await vault.importData(Data(), name: "CON.txt", parent: nil)
        try await vault.importData(Data("saved note".utf8), name: "note.txt", parent: nil)
        let files = try await vault.allFiles(), note = try XCTUnwrap(files.first { $0.name == "note.txt" })
        try await vault.saveText(note.id, text: "edited note uses a fresh content UUID")
        let media = try XCTUnwrap(files.first { $0.name == "video?.mp4" })
        try await vault.savePlaylists([MediaPlaylist(name: "Encrypted collection", entries: [PlaylistReference(item: media.id)])])
        func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let expected: [String: Any] = ["passcode": "2468", "files": [
            "Café/video?.mp4": hex(data), "CON.txt": hex(Data()), "note.txt": hex(Data("edited note uses a fresh content UUID".utf8))
        ]]
        try JSONSerialization.data(withJSONObject: expected, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("Expected.json"))
        await vault.lock()
    }
}
