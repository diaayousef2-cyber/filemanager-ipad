import Foundation
import XCTest
@testable import FileManagerCore

final class BackupMetadataTests: XCTestCase {
    func testBackupRejectsUnreadableSideDocumentBeforePublishingAndPreservesPriorCopy() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("Backups")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        var book = ResumeBook()
        _ = book.record(key: UUID().uuidString, name: "kept", position: 90, duration: 600, now: .distantPast)
        try await vault.saveResumeBook(book)
        let source = vault.root.appendingPathComponent("resume.dat")
        let sound = try Data(contentsOf: source)
        let good = try await vault.backup(into: destination, session: session)
        let copied = good.folder.appendingPathComponent("Index/resume.dat")
        XCTAssertEqual(try Data(contentsOf: copied), sound)
        // No valid metadata (including the saved backup) may be replaced or
        // quietly omitted when the live side document has become unreadable.
        let damaged = Data([0x01, 0x02, 0x03])
        try damaged.write(to: source)
        do {
            _ = try await vault.backup(into: destination, session: session)
            XCTFail("A backup reported complete even though its side document cannot be restored")
        } catch {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.path), [good.folder.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: copied), sound)
        XCTAssertEqual(try Data(contentsOf: source), damaged)
        await vault.lock()
    }

    func testSecondLibraryMetadataFailurePrecedesMainMediaAndLeavesNoStage() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("Backups")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let main = try await vault.setupSession(passcode: "2468")
        try await vault.setSecondPasscode("1357", session: main)
        _ = try await vault.createText(name: "main.txt", text: "should not be copied", parent: nil)
        await vault.lock()
        _ = try await vault.unlockSession(passcode: "1357")
        var book = ResumeBook()
        _ = book.record(key: UUID().uuidString, name: "spare", position: 90, duration: 600, now: .distantPast)
        try await vault.saveResumeBook(book)
        await vault.lock()
        let paths = try fm.subpathsOfDirectory(atPath: vault.root.path).filter { $0.hasSuffix("/resume.dat") }
        XCTAssertEqual(paths.count, 1)
        let side = vault.root.appendingPathComponent(try XCTUnwrap(paths.first))
        let damaged = Data([0x03, 0x02, 0x01])
        try damaged.write(to: side)
        let reopened = try await vault.unlockSession(passcode: "2468")
        do {
            _ = try await vault.backup(into: destination, session: reopened) { _, _ in
                XCTFail("Main media should not be copied when the second library has unreadable settings")
            }
            XCTFail("Both libraries must pass metadata checks")
        } catch {}
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: side), damaged)
        await vault.lock()
    }

}
