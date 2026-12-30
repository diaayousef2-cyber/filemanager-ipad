import Foundation
import XCTest
@testable import FileManagerCore

final class ResumeBackupCapacityTests: XCTestCase {
    func testLongHistorySurvivesRealVaultWriteBackupValidationAndFreshRestore() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("Backups")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let token = try await source.setupSession(passcode: "2468"), book = ResumeEncodingTests.largeBook()
        try await source.saveResumeBook(book)
        let reopened = try await source.checkedResumeBook(session: token)
        XCTAssertEqual(reopened, book)
        let backup = try await source.backup(into: destination, session: token)
        let fresh = VaultStore(root: root.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        _ = try await fresh.restore(from: backup.folder, passcode: "2468")
        let restored = try await fresh.checkedResumeBook()
        XCTAssertEqual(restored, book)
        await source.lock(); await fresh.lock()
    }
}
