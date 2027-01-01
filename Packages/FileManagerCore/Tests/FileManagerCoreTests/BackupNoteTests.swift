import Foundation
import XCTest
@testable import FileManagerCore

/// The note of the last backup, sealed in the library, and how much came in since.
final class BackupNoteTests: XCTestCase {
    func testNoteIsSealedAndCountsWhatCameAfter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let folder = try await vault.createFolder(name: "A", parent: nil)
        _ = try await vault.createText(name: "before.txt", text: "1", parent: folder.id)
        try await Task.sleep(for: .milliseconds(20))
        let began = Date()
        try await Task.sleep(for: .milliseconds(20))
        let nothing = try await vault.added(after: began, session: session)
        XCTAssertEqual(nothing.files, 0); XCTAssertEqual(nothing.bytes, 0)

        _ = try await vault.createText(name: "after.txt", text: "1234", parent: folder.id)
        let gone = try await vault.createText(name: "deleted.txt", text: "12", parent: nil)
        _ = try await vault.createFolder(name: "B", parent: nil)
        try await vault.moveToTrash([gone.id], session: session)
        let since = try await vault.added(after: began, session: session)
        XCTAssertEqual(since.files, 1, "folders and deleted files do not count"); XCTAssertEqual(since.bytes, 4)

        // The color of the folders and the note live in one record and keep each other.
        var look = try await vault.look(session: session)
        XCTAssertNil(look.backup)
        look.folderTone = "sand"; try await vault.saveLook(look, session: session)
        look = try await vault.look(session: session)
        look.backup = BackupNote(began: began, folder: "UsbDriveCopy"); try await vault.saveLook(look, session: session)
        let kept = try await vault.look(session: session)
        XCTAssertEqual(kept.folderTone, "sand"); XCTAssertEqual(kept.backup?.folder, "UsbDriveCopy")
        XCTAssertEqual(kept.backup.map { abs($0.began.timeIntervalSince(began)) < 0.001 }, true)
        await vault.lock()
        do { _ = try await vault.added(after: began, session: session); XCTFail("A closed library told what is in it") } catch {}
        for name in try FileManager.default.subpathsOfDirectory(atPath: vault.root.path) {
            guard let data = try? Data(contentsOf: vault.root.appendingPathComponent(name)) else { continue }
            XCTAssertNil(data.range(of: Data("UsbDriveCopy".utf8)), name)
        }
    }

    /// What versions before the note wrote opens as before.
    func testOlderLookOpens() throws {
        let old = try JSONDecoder().decode(LibraryLook.self, from: Data(#"{"folderTone":"clay"}"#.utf8))
        XCTAssertEqual(old, LibraryLook(folderTone: "clay")); XCTAssertNil(old.backup)
    }

    /// Backups no longer wait for each other in the list of jobs: a second update of the same one must not empty the first one's
    /// unfinished files, or remove what it has just added.
    func testTwoUpdatesOfOneBackupDoNotMeet() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), drive = root.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        _ = try await vault.createText(name: "a.txt", text: "1", parent: nil)
        _ = try await vault.backup(into: drive)
        _ = try await vault.createText(name: "b.txt", text: "2", parent: nil)
        let one = try await vault.backupToUpdate(in: drive), two = try await vault.backupToUpdate(in: drive)
        let entered = expectation(description: "first update entered its copy phase")
        let first = try XCTUnwrap(one), second = try XCTUnwrap(two), gate = Gate(entered: entered)
        let running = Task { try await vault.updateBackup(first) { _, _ in gate.pass() } }
        defer { gate.open(); running.cancel() }
        await fulfillment(of: [entered], timeout: 5)
        guard gate.reached else { return } // fulfillment already recorded the missing callback
        do { _ = try await vault.updateBackup(second); XCTFail("Two updates ran at once") } catch FMError.unsupported {}
        XCTAssertFalse(gate.timedOut, "The second update waited for the first instead of refusing the collision")
        gate.open()
        let report = try await running.value
        XCTAssertEqual(report.updated, 1); XCTAssertEqual(report.damaged, [])
        // And once it has ended the next one may begin.
        let next = try await vault.backupToUpdate(in: drive)
        let again = try await vault.updateBackup(XCTUnwrap(next))
        XCTAssertEqual(again.updated, 0)
    }
    /// Holds whoever passes until it is opened, ten seconds at most.
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private let entered: XCTestExpectation
        private var closed = true, held = false, expired = false
        init(entered: XCTestExpectation) { self.entered = entered }
        var reached: Bool { condition.withLock { held } }
        var timedOut: Bool { condition.withLock { expired } }
        func pass() {
            condition.lock(); defer { condition.unlock() }
            if !held { held = true; entered.fulfill() }
            let limit = Date().addingTimeInterval(10)
            while closed {
                if !condition.wait(until: limit) { expired = true; closed = false; condition.broadcast() }
            }
        }
        func open() { condition.withLock { closed = false; condition.broadcast() } }
    }
}
