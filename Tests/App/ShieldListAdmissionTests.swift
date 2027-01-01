import Foundation
import XCTest
@testable import FileManager

@MainActor final class ShieldListAdmissionTests: XCTestCase {
    private func makeWindows() throws -> (BrowserModel, BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let shield = BrowserShield(directory: root.appendingPathComponent("Lists"), bundle: nil, store: nil)
        let first = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: shield)
        return (first, BrowserModel(following: first, window: UUID()), root)
    }

    private func entry(_ url: URL) -> (ShieldCustomList, ShieldListState) {
        (ShieldCustomList(id: url.lastPathComponent, title: url.lastPathComponent, url: url), ShieldListState(enabled: true))
    }

    func testTwoWindowsCannotDownloadTheSameCustomListOrClaimTheLastSlotTwice() async throws {
        let (first, second, root) = try makeWindows()
        defer { second.windowClosed(); first.tearDown(); try? FileManager.default.removeItem(at: root) }
        let limit = ShieldSettings.maximumCustomLists
        for i in 0..<(limit - 2) {
            let url = try XCTUnwrap(URL(string: "https://fixture.test/seed-\(i)"))
            first.preferences.shield.custom.append(entry(url).0)
        }
        var loads: [String] = []
        let accepted = await first.addFilterList("https://fixture.test/a") { a in
            loads.append(a.lastPathComponent)
            // Suspend the first add while the second window tries the same URL, then its own URL.
            let duplicate = await second.addFilterList(a.absoluteString) { url in
                XCTFail("A duplicate must not start a second download"); return self.entry(url)
            }
            XCTAssertFalse(duplicate)
            let distinct = await second.addFilterList("https://fixture.test/b") { b in
                loads.append(b.lastPathComponent)
                let overflow = await first.addFilterList("https://fixture.test/c") { url in
                    XCTFail("No custom list slot remains"); return self.entry(url)
                }
                XCTAssertFalse(overflow)
                return self.entry(b)
            }
            XCTAssertTrue(distinct)
            return self.entry(a)
        }
        XCTAssertTrue(accepted)
        XCTAssertEqual(loads, ["a", "b"])
        let settings = first.preferences.shield
        XCTAssertEqual(settings.custom.count, limit)
        XCTAssertEqual(Set(settings.custom.map(\.url)).count, limit)
        let reopened = try JSONDecoder().decode(ShieldSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(reopened.custom, settings.custom)
    }

    func testFailedAddFreesTheURLAndSlotForAnotherWindow() async throws {
        let (first, second, root) = try makeWindows()
        defer { second.windowClosed(); first.tearDown(); try? FileManager.default.removeItem(at: root) }
        let address = "https://fixture.test/retry"
        let failed = await first.addFilterList(address) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertFalse(failed)
        let retry = await second.addFilterList(address) { self.entry($0) }
        XCTAssertTrue(retry)
        XCTAssertEqual(first.preferences.shield.custom.map(\.id), ["retry"])
    }
}
