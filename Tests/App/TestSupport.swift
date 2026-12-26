import CryptoKit
import XCTest
@testable import FileManager
import FileManagerCore

extension AppModel {
    /// A model on a scratch folder with an in-memory device key store, like a fresh iPad.
    static func testing(_ root: URL, keys: DeviceKeyStore = MemoryDeviceKeyStore()) -> AppModel { AppModel(documents: root, keys: keys) }
    /// Creates the private library on first use, otherwise unlocks it with the passcode.
    func openTestVault(_ passcode: String = "2468") async throws {
        let exists = await vault.exists
        if exists { try await unlock(passcode); return }
        try await createVault(passcode: passcode)
    }
    /// Opens a standard folder the way a person does: from the top of My Files, where its tile
    /// sits (these taps also count toward the private library's folder sequence).
    func openStandardFolder(_ name: String) {
        if destination != .files || !breadcrumbs.isEmpty { goToBreadcrumb(-1) }
        if let anchor = Self.publicChain(name).first { navigate(anchor) }
    }
    /// Waits until no job runs and the listing is current.
    func settled(timeout: TimeInterval = 15) async throws {
        // Let refreshes scheduled by navigation and finished jobs start before waiting on them.
        try await Task.sleep(for: .milliseconds(200))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(timeout)
        func waitForIdle() async throws {
            while operations.hasActive || loading || filtering {
                let now = clock.now
                guard now < deadline else {
                    let state = "active jobs: \(operations.hasActive), listing: \(loading), filtering: \(filtering)"
                    throw NSError(domain: "FileManagerTests.AppModel", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for the app to settle (\(state))."])
                }
                try await clock.sleep(until: min(deadline, now + .milliseconds(20)))
            }
        }
        try await waitForIdle()
        try await Task.sleep(for: .milliseconds(150))
        try await waitForIdle()
    }
}

extension BrowserShield {
    /// Rules the browser tests rely on; small enough to compile in milliseconds, so tests never wait for
    /// (or compete with) the full bundled lists. `testBundledListsCompileInWebKit` covers those.
    static let fixtureList = """
    [Adblock Plus 2.0]
    ! Title: Shield test list
    ||127.0.0.1^*/browser-shield/ad-script.js
    /browser-shield/tracker.gif$image
    127.0.0.1##.shield-ad
    ##ins.adsbygoogle[data-ad-client]
    ##.lazy-ad
    ##.late-ad
    ~localhost##.other-ad
    127.0.0.1##+js(set, adblockDetected, false)
    127.0.0.1##.story:has-text(Sponsored)
    ||127.0.0.1^*/browser-shield/malware$document
    """

    /// A shield over `fixtureList` with its own bundle folder and support directory under `root`.
    static func fixture(in root: URL, list: String = fixtureList, volatile: Bool = false) throws -> BrowserShield {
        let bundle = root.appendingPathComponent("ShieldBundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let data = Data(list.utf8)
        try data.write(to: bundle.appendingPathComponent("test.txt"))
        try Data("com\nnet\norg\n".utf8).write(to: bundle.appendingPathComponent("suffixes.txt"))
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let manifest: [String: Any] = [
            "generated": "2026-12-01T00:00:00Z",
            "lists": [["id": "test", "title": "Test", "summary": "Fixture rules", "category": "ads", "url": "", "file": "test.txt",
                       "version": "1", "sha256": sha, "bytes": data.count, "default": true]],
            "suffixes": ["file": "suffixes.txt"]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: bundle.appendingPathComponent("manifest.json"))
        return BrowserShield(directory: root.appendingPathComponent("Shield"), bundle: bundle, volatile: volatile)
    }
}

extension DownloadCenter {
    /// A download center on a scratch folder (public library plus an unopened private library).
    static func testing(_ root: URL) -> DownloadCenter {
        DownloadSettings().save()
        let store = PublicStore(root: root.appendingPathComponent("Public", isDirectory: true), trash: root.appendingPathComponent("System Resources/Trash", isDirectory: true))
        return DownloadCenter(support: root.appendingPathComponent("System Resources", isDirectory: true), publicStore: store, vault: VaultStore(root: root.appendingPathComponent("Private", isDirectory: true), keys: MemoryDeviceKeyStore()))
    }
    /// Waits until every download in the list has stopped (finished, failed or paused).
    func settle(timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        try await Task.sleep(for: .milliseconds(100))
        while items.contains(where: { $0.state.active || $0.state == .queued }) || !running.isEmpty {
            guard Date() < deadline else { XCTFail("Downloads did not finish: \(items.map { "\($0.name) \($0.state)" })"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
        // What a relaunch reads: the records written so far.
        await writer.flush()
    }
    func item(_ id: UUID?) -> DownloadItem? { items.first { $0.id == id } }
}

extension MediaStage {
    var mainItem: MediaItem? { state.main.flatMap { item($0.id) } }
}
extension StageState {
    var pictureCount: Int { windows.filter { $0.mode != .main }.count }
}

@MainActor final class AppSettlingTests: XCTestCase {
    func testBusyAppDoesNotReportSuccessAfterDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        model.loading = true
        do {
            try await model.settled(timeout: 0.02)
            XCTFail("An app that was still loading was reported idle.")
        } catch {
            XCTAssertEqual((error as NSError).domain, "FileManagerTests.AppModel")
            XCTAssertTrue(error.localizedDescription.contains("listing: true"))
        }
        model.loading = false
        try await model.settled()
    }
}
