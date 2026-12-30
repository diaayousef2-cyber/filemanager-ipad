import Foundation
import XCTest
@testable import FileManager

@MainActor final class ShieldUpdateCustodyTests: XCTestCase {
    func testBundledResetDuringUpdateKeepsBothEarlierAndInFlightListsReset() async throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("Bundled")
        try files.createDirectory(at: bundle, withIntermediateDirectories: true)
        let shield = BrowserShield(directory: root, bundle: bundle, store: nil)
        let folder = root.appendingPathComponent("Lists")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: shield)
        let second = BrowserModel(following: first, window: UUID())
        defer { second.windowClosed(); first.tearDown(); try? files.removeItem(at: root) }
        let ids = ["earlier", "in-flight", "unaffected"]
        var settings = first.preferences.shield
        for id in ids {
            let url = try XCTUnwrap(URL(string: "https://fixture.test/" + id))
            let bundled = Data(("bundled-" + id).utf8)
            try bundled.write(to: bundle.appendingPathComponent(id + ".txt"))
            shield.catalog.append(ShieldListInfo(id: id, title: id, summary: "", category: "ads", enabledByDefault: true,
                                                 url: url, bundledFile: id + ".txt", bundledVersion: "bundled", bundledSHA: BrowserShield.fingerprint(bundled), custom: false))
            let data = Data(("old-" + id).utf8)
            try data.write(to: folder.appendingPathComponent(id + ".txt"))
            settings.lists[id] = ShieldListState(enabled: true, updated: Date(), version: "old", sha256: BrowserShield.fingerprint(data), bytes: data.count)
        }
        first.preferences.shield = settings
        var calls: [String] = [], publications = 0
        let result = await shield.update(settings, fetching: { url, _ in
            let id = url.lastPathComponent
            calls.append(id)
            if id == "in-flight" {
                // One copy has already been written. A second request is outstanding. Reset both from the other window.
                let written = try Data(contentsOf: folder.appendingPathComponent("earlier.txt"))
                XCTAssertEqual(written, Data("new-earlier".utf8))
                second.resetFilterList("earlier")
                second.resetFilterList("in-flight")
            }
            return ("new-" + id, "new")
        }, publish: { updates in
            publications += 1
            XCTAssertTrue(shield.updating)
            first.mergeListUpdates(updates, automatic: false, only: nil)
        })
        XCTAssertEqual(calls, ids)
        XCTAssertEqual(publications, 1)
        XCTAssertFalse(shield.updating)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(Set(result.states.keys), ["unaffected"])
        for id in ids.prefix(2) {
            XCTAssertNil(first.preferences.shield.lists[id]?.sha256)
            XCTAssertEqual(first.preferences.shield.lists[id]?.enabled, true)
            XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent(id + ".txt").path))
            let chosen = try XCTUnwrap(shield.sources(first.preferences.shield).first { $0.id == id }?.file)
            XCTAssertEqual(try Data(contentsOf: chosen), Data(("bundled-" + id).utf8))
        }
        let kept = try Data(contentsOf: folder.appendingPathComponent("unaffected.txt"))
        XCTAssertEqual(kept, Data("new-unaffected".utf8))
        XCTAssertEqual(first.preferences.shield.lists["unaffected"]?.sha256, BrowserShield.fingerprint(kept))
    }
}
