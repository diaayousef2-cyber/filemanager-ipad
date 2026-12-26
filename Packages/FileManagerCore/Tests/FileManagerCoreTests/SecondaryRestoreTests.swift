import Foundation
import XCTest
@testable import FileManagerCore

final class SecondaryRestoreTests: XCTestCase {
    private enum Damage { case missingDirectory, truncatedBlob }

    func testMissingSecondaryDirectoryReportsPartialAndPreservesMain() async throws {
        try await check(.missingDirectory)
    }
    func testTruncatedSecondaryFileReportsPartialWithoutRevealingNames() async throws {
        try await check(.truncatedBlob)
    }

    private func check(_ damage: Damage) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let backup = VaultStore(root: root.appendingPathComponent("Backup"), keys: MemoryDeviceKeyStore())
        try await backup.setup(passcode: "2468")
        let primary = try await backup.createText(name: "main.txt", text: "primary bytes", parent: nil)
        try await backup.setSecondPasscode("8024")
        await backup.lock()
        try await backup.unlock(passcode: "8024")
        let secret = try await backup.createText(name: "not-in-report.txt", text: "keep source", parent: nil)
        await backup.lock()
        let catalog = try VaultCatalog.read(backup.root)
        let master = try XCTUnwrap(catalog.open("2468"))
        let secondary = try XCTUnwrap(catalog.openSpare(using: master)).directory(in: backup.root)
        let blob = VaultStore.blob(secret.storageID, in: secondary)
        var damagedBytes: Data?
        switch damage {
        case .missingDirectory:
            try fm.removeItem(at: secondary)
        case .truncatedBlob:
            let shortened = Data(try Data(contentsOf: blob).dropLast())
            try shortened.write(to: blob)
            damagedBytes = shortened
        }
        let fresh = VaultStore(root: root.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let result = try await fresh.restore(from: backup.root, passcode: "2468")
        XCTAssertTrue(result.incomplete)
        XCTAssertEqual(result.files, 1)
        XCTAssertTrue(result.missing.isEmpty, "No secondary names should be disclosed")
        let opened = try await fresh.reader(for: primary.id)
        XCTAssertEqual(try opened.all(), Data("primary bytes".utf8))
        await fresh.release(opened); await fresh.lock()
        if let damagedBytes { XCTAssertEqual(try Data(contentsOf: blob), damagedBytes) }
        else { XCTAssertFalse(fm.fileExists(atPath: secondary.path)) }
    }
}
