import Foundation
import XCTest
@testable import FileManagerCore

final class SettingsSessionTests: XCTestCase {
    func testLateSettingsActionsCannotOperateOnAReopenedVault() async throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let store = VaultStore(root: dir.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let first = try await store.setupSession(passcode: "2468")
        try await store.setSecondPasscode("1357", session: first)
        _ = try await store.createText(name: "kept.txt", text: "kept", parent: nil)
        await store.lock()
        let current = try await store.unlockSession(passcode: "2468")
        XCTAssertNotEqual(first, current)
        let exported = dir.appendingPathComponent("Plaintext")
        let before = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        func refused(_ action: () async throws -> Void, line: UInt = #line) async {
            do { try await action(); XCTFail("A stale Settings action ran", line: line) }
            catch { XCTAssertEqual(error as? FMError, .locked, line: line) }
        }
        await refused { try await store.exportDecrypted(to: exported, session: first) }
        await refused { _ = try await store.backup(into: dir, session: first) }
        await refused { _ = try await store.prepareReplacement(from: dir, passcode: "2468", session: first) }
        await refused { try await store.removeSecondPasscode(erasingContents: true, session: first) }
        await refused { try await store.changePasscode(current: "2468", new: "1111", session: first) }
        await refused { try await store.setSecondPasscode("9753", session: first) }
        await refused { try await store.disableBiometrics(session: first) }
        await refused { try await store.enableBiometrics(passcode: "2468", session: first) }
        await refused { _ = try await store.verifySample(session: first) }
        await refused { _ = try await store.recoverLostFiles(session: first) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), before)
        try await store.exportDecrypted(to: exported, session: current)
        XCTAssertEqual(try Data(contentsOf: exported.appendingPathComponent("kept.txt")), Data("kept".utf8))
        await store.lock()
        try await store.unlock(passcode: "1357")
        let info = try await store.security()
        XCTAssertFalse(info.mainLibrary)
        await store.lock()
    }
}
