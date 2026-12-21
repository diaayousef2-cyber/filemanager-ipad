import XCTest
@testable import FileManager

@MainActor final class VaultPromptTests: XCTestCase {
    func testObsoleteBiometricAvailabilityDoesNotOfferUnlock() async {
        var current = true, calls = 0
        let changedWhileChecking = await VaultBiometricOffer.available(while: { current }) {
            calls += 1
            // Dismissal, another prompt, or a lock changed the screen while suspended.
            current = false
            return true
        }
        XCTAssertFalse(changedWhileChecking)
        let neverStarted = await VaultBiometricOffer.available(while: { current }) { calls += 1; return true }
        XCTAssertFalse(neverStarted); XCTAssertEqual(calls, 1)
        current = true
        let cancelledWhileChecking = await Task { @MainActor in
            await VaultBiometricOffer.available(while: { current }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }.value
        XCTAssertFalse(cancelledWhileChecking)
        let stillThere = await VaultBiometricOffer.available(while: { current }) { true }
        XCTAssertTrue(stillThere)
    }
}
