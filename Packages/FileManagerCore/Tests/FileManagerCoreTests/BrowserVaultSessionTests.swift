import Foundation
import XCTest
@testable import FileManagerCore

final class BrowserVaultSessionTests: XCTestCase {
    func testAnEarlierUnlockCannotCommitBrowserStateOrSealRecoveryForANewerUnlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        let original = try await vault.setupSession(passcode: "2468")
        let initial = Data("first browser state".utf8), fresh = Data("current browser state".utf8)
        try await vault.saveBrowserState(initial, part: .library, session: original)
        await vault.lock()
        let reopened = try await vault.unlockSession(passcode: "2468")
        XCTAssertNotEqual(original, reopened)
        try await vault.saveBrowserState(fresh, part: .library, session: reopened)
        do { try await vault.saveBrowserState(initial, part: .library, session: original); XCTFail("An old browser overwrote the new state") } catch FMError.locked {}
        do { _ = try await vault.browserRecoveryBase(.library, session: original); XCTFail("An old draft acquired a new baseline") } catch FMError.locked {}
        do { _ = try await vault.sealWorkspace(initial, session: original); XCTFail("An old draft was sealed for the new unlock") } catch FMError.locked {}
        let actual = try await vault.browserState(), base = try await vault.browserRecoveryBase(.library, session: reopened)
        let envelope = try await vault.sealWorkspace(fresh, session: reopened), unsealed = try await vault.openWorkspace(envelope)
        XCTAssertEqual(actual[.library], fresh)
        XCTAssertEqual(base, Checksum.sha256(fresh))
        XCTAssertEqual(unsealed, fresh)
    }
}
