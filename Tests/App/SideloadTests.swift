import XCTest
@testable import FileManager

/// Budgets by what the process may use, and the screenshot cover on real windows.
@MainActor final class SideloadTests: XCTestCase {
    private let gigabyte = 1_073_741_824

    func testBudgetsFollowTheProcessLimit() {
        XCTAssertEqual(MemoryShare.scaled(96, 384, limit: gigabyte), 96)
        XCTAssertEqual(MemoryShare.scaled(96, 384, limit: 3 * gigabyte), 240)
        XCTAssertEqual(MemoryShare.scaled(96, 384, limit: 12 * gigabyte), 384)
        XCTAssertEqual(MemoryShare.scaled(2, 4, limit: MemoryShare.small + 1), 2)
        XCTAssertEqual(MemoryShare.scaled(96, 384, limit: MemoryShare.guess(physical: UInt64(16 * gigabyte))), 384)
    }
    func testOneFileNeverTakesTheLastMemory() {
        XCTAssertEqual(MemoryShare.momentary(least: 64, most: 256, available: nil), 256)
        XCTAssertEqual(MemoryShare.momentary(least: 64, most: 256, available: 4_000), 256)
        XCTAssertEqual(MemoryShare.momentary(least: 64, most: 256, available: 400), 100)
        XCTAssertEqual(MemoryShare.momentary(least: 64, most: 256, available: 0), 64)
    }

    private func mask(_ window: UIWindow) -> UInt32 { (window.layer.value(forKey: "disableUpdateMask") as? NSNumber)?.uint32Value ?? 0 }

    func testCoverComesAtOnceReachesNewWindowsAndLeavesNothingBehind() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let screens = ScreenGuard()
        try XCTSkipIf(screens.support == .missing, "This iPadOS has no such property.")
        // The app's own guard may still cover windows after a test that opened a library: this one looks at its own alone.
        ScreenGuard.shared.update(showing: false, wanted: false)
        let first = UIWindow(windowScene: scene); first.isHidden = false
        defer { first.isHidden = true; screens.update(showing: false, wanted: false) }
        let before = mask(first)

        screens.update(showing: true, wanted: false); XCTAssertEqual(mask(first), before)
        screens.update(showing: true, wanted: true); XCTAssertNotEqual(mask(first), before)
        let later = UIWindow(windowScene: scene); later.isHidden = false
        defer { later.isHidden = true }
        XCTAssertNotEqual(mask(later), 0, "A window that appears later is covered too")

        // Locked: still covered while the last private screens leave.
        screens.update(showing: false, wanted: true); XCTAssertNotEqual(mask(first), before)
        // Switched off: at once.
        screens.update(showing: false, wanted: false)
        XCTAssertEqual(mask(first), before); XCTAssertEqual(mask(later), 0)
    }

    func testNothingPublicMentionsIt() {
        XCTAssertTrue(SettingsEntry.search("screenshots", inLibrary: false).isEmpty)
        XCTAssertEqual(SettingsEntry.search("screenshots", inLibrary: true).first?.id, "security.screenshots")
    }
}
