import Foundation
import UIKit
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class BrowserRecoveryTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPwd/v6HwAE3AJ6zM4FjgAAAABJRU5ErkJggg==")!

    func testPagePreviewCachesOnlyMatchingURLAndFaviconFailuresExpire() throws {
        var limits = IconBackoff(capacity: 3, retry: .seconds(20))
        let now = ContinuousClock.now
        for name in ["a", "b", "c", "d"] { limits.record(name, now: now) }
        XCTAssertFalse(limits.blocked("a", now: now))
        XCTAssertTrue(limits.blocked("d", now: now))
        XCTAssertFalse(limits.blocked("fresh", now: now))
        XCTAssertFalse(limits.blocked("d", now: now.advanced(by: .seconds(20))))
        let previews = PageImagePreviews()
        let signed = try XCTUnwrap(URL(string: "https://cdn.example/image?size=200"))
        let other = try XCTUnwrap(URL(string: "https://cdn.example/image?size=120"))
        let picture = try XCTUnwrap(UIImage(data: png))
        previews.store(picture, for: signed)
        XCTAssertTrue(previews.image(signed) === picture)
        XCTAssertNil(previews.image(other))
        XCTAssertNil(PageImagePreviews().image(signed), "unrelated/private picker cannot see another page's cache")
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testLockRecoversFailedFinalBookmarkWriteOnlyInTheSameVault() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start()
        try await model.openTestVault()
        let browser = try XCTUnwrap(model.privateBrowser), owner = try XCTUnwrap(browser.recoveryOwner)
        try await model.vault.setSecondPasscode("1357")
        let blocked = model.vault.root.appendingPathComponent("browser-library.dat")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data([1]).write(to: blocked.appendingPathComponent("barrier"))
        let id = try XCTUnwrap(browser.addBookmark(title: "Do not lose this bookmark", address: "https://example.org/recover", in: nil))
        model.lock()
        XCTAssertNil(model.privateBrowser, "privacy must not wait on persistent storage")
        await model.pendingLock?.value
        let known = try XCTUnwrap(model.browserDrafts.items[owner]?.first)
        XCTAssertEqual(known.part, .library)
        XCTAssertNil(known.sealed.range(of: Data("Do not lose this bookmark".utf8)))
        try await model.openTestVault("1357")
        let separate = try XCTUnwrap(model.privateBrowser)
        XCTAssertNotEqual(separate.recoveryOwner, owner)
        XCTAssertNil(separate.bookmarks.item(id))
        XCTAssertEqual(model.browserDrafts.items[owner]?.count, 1)
        model.lock(); await model.pendingLock?.value
        try FileManager.default.removeItem(at: blocked)
        try await model.openTestVault()
        let again = try XCTUnwrap(model.privateBrowser)
        XCTAssertEqual(again.bookmarks.item(id)?.title, "Do not lose this bookmark")
        XCTAssertNil(model.browserDrafts.items[owner], "durably replayed, then released from RAM")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked.path))
        model.lock(); await model.pendingLock?.value
    }

    func testConflictPreservesOriginalAndCanSaveSeparatePrivateCopy() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        _ = try await vault.browserState()
        let owner = try await vault.browserRecoveryContext().vaultID, memory = BrowserDraftMemory()
        let mine = Data(#"{"version":"my draft"}"#.utf8), newer = Data(#"{"version":"externally changed"}"#.utf8)
        let draft = BrowserRecoveryDraft(part: "library", base: nil, data: mine, requiresDecision: false)
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let sealed = try await vault.sealWorkspace(encoder.encode(draft))
        var report = BrowserLockDrafts()
        report.sealed[.library] = sealed
        await memory.remember(report, owner: owner, vault: vault)
        try await vault.saveBrowserState(newer, part: .library)
        let current = try await vault.browserState()
        let final = await memory.recover(owner: owner, vault: vault, state: current, active: { true })
        XCTAssertEqual(final[.library], newer)
        let pending = try XCTUnwrap(memory.items[owner]?.first)
        let name = try await memory.keepCopy(pending, owner: owner, vault: vault)
        let files = try await vault.list(parent: nil)
        let copy = try XCTUnwrap(files.first { $0.name == name })
        let reader = try await vault.reader(for: copy.id)
        XCTAssertEqual(try reader.read(offset: 0, count: mine.count), mine)
        await vault.release(reader)
        let original = try await vault.browserState()
        XCTAssertEqual(original[.library], newer)
        XCTAssertNil(memory.items[owner])
    }

    func testInvalidSessionJSONDoesNotOverwriteHealthyHistoryOrSiteData() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let opening = try await vault.setupSession(passcode: "2468")
        let profile = UUID()
        var history = BrowsingHistory()
        history.record(title: "Previous", address: "https://example.org/earlier", session: profile)
        struct Website: Encodable { let cookies: [UUID: [String]]; let storage: [UUID: [String: [String: String]]] }
        let saved: [VaultBrowserPart: Data] = [
            .sessions: Data(#"{"sessions":[]}"#.utf8), .history: try JSONEncoder().encode(history),
            .websiteData: try JSONEncoder().encode(Website(cookies: [:], storage: [profile: ["https://example.org": ["theme": "amber"]]]))
        ]
        for (part, document) in saved { try await vault.saveBrowserState(document, part: part) }
        let state = try await vault.browserState()
        let browser = BrowserModel(vault: vault, state: state, session: opening, shield: try BrowserShield.fixture(in: root, volatile: true))
        XCTAssertEqual(browser.selectedSession, profile)
        XCTAssertEqual(browser.history.entries, history.entries)
        XCTAssertEqual(browser.vaultStoredHosts(profile), ["example.org"])
        XCTAssertTrue(browser.protectedParts.isSuperset(of: [.sessions, .history, .websiteData]))
        browser.history.record(title: "New visit", address: "https://example.org/new", session: profile)
        browser.save(.sessions); browser.save(.history); browser.save(.websiteData)
        browser.beginVaultLock()
        let result = await browser.finishVaultLock()
        XCTAssertEqual(Set(result.sealed.keys), [.sessions, .history, .websiteData])
        let after = try await vault.browserState()
        XCTAssertEqual(after, saved)
        let historyDraft = try XCTUnwrap(result.sealed[.history])
        let envelope = try await vault.openWorkspace(historyDraft)
        let decoded = try PropertyListDecoder().decode(BrowserRecoveryDraft.self, from: envelope)
        XCTAssertTrue(decoded.requiresDecision)
        let recoveredHistory = try JSONDecoder().decode(BrowsingHistory.self, from: decoded.data)
        XCTAssertEqual(recoveredHistory.entries.count, 2)
    }

    func testOldPrivateBrowserCannotFlushChangesOrMakeRecoveryDraftAfterVaultReopens() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let original = try await vault.setupSession(passcode: "2468")
        let browser = BrowserModel(vault: vault, state: [:], session: original, shield: try BrowserShield.fixture(in: root, volatile: true))
        browser.history.record(title: "From old session", address: "https://old.example/", session: browser.selectedSession)
        browser.save(.history)
        await vault.lock()
        let current = try await vault.unlockSession(passcode: "2468")
        let expected = Data("newer history".utf8)
        try await vault.saveBrowserState(expected, part: .history, session: current)
        browser.beginVaultLock()
        let result = await browser.finishVaultLock()
        let kept = try await vault.browserState()
        XCTAssertEqual(kept[.history], expected)
        XCTAssertTrue(result.unsaved.contains(.history))
        XCTAssertNil(result.sealed[.history], "Never seal an old browser's draft under a replacement session.")
    }

    @MainActor private final class Gate {
        private(set) var entered = false
        private var opened = false
        private var continuation: CheckedContinuation<Void, Never>?
        func hold() async {
            entered = true
            await withCheckedContinuation { waiter in
                if opened { waiter.resume() } else { continuation = waiter }
            }
        }
        func open() {
            opened = true
            let waiter = continuation
            continuation = nil
            waiter?.resume()
        }
    }

    func testWebpageCaptureCannotFinishAfterSameURLReload() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        let downloads = DownloadCenter.testing(root)
        browser.downloads = downloads
        let tab = browser.selectedTab, view = browser.currentView
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/browser-controls/first"))
        browser.navigate(page.absoluteString)
        let loaded = ContinuousClock.now + .seconds(20)
        while (view.url != page || view.isLoading) && ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(view.url, page)
        let gate = Gate()
        let old = try XCTUnwrap(browser.saveCapture("old.html", tab: tab, source: page) {
            await gate.hold(); return Data("old document".utf8)
        })
        let entered = ContinuousClock.now + .seconds(3)
        while !gate.entered && ContinuousClock.now < entered { await Task.yield() }
        XCTAssertTrue(gate.entered)
        view.reload()
        let navigated = ContinuousClock.now + .seconds(5)
        while !old.isCancelled && ContinuousClock.now < navigated { try await Task.sleep(for: .milliseconds(20)) }
        gate.open(); await old.value
        XCTAssertTrue(old.isCancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/old.html").path))
        let finished = ContinuousClock.now + .seconds(8)
        while view.isLoading && ContinuousClock.now < finished { try await Task.sleep(for: .milliseconds(20)) }
        let valid = try XCTUnwrap(browser.saveCapture("new.html", tab: tab, source: page) { Data("new document".utf8) })
        await valid.value
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/new.html")), Data("new document".utf8))
    }

    func testImageExportPreservesOriginalBytesAndRejectsLatePrivateCompletion() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let opening = try await vault.setupSession(passcode: "2468")
        let browser = BrowserModel(vault: vault, state: [:], session: opening, shield: try BrowserShield.fixture(in: root, volatile: true))
        let tab = browser.selectedTab
        _ = browser.currentView
        let image = try XCTUnwrap(URL(string: "data:image/png;base64," + png.base64EncodedString()))
        var received = [Data](), types = [String]()
        let accepted = try XCTUnwrap(browser.exportImage(image, tab: tab, page: nil, submit: { data, type in received.append(data); types.append(type) }))
        await accepted.value
        XCTAssertEqual(received, [png]); XCTAssertEqual(types, ["public.png"])
        let gate = Gate()
        let waiting = try XCTUnwrap(browser.exportImage(image, tab: tab, page: nil, prepare: { await gate.hold() }, submit: { data, _ in received.append(data) }))
        let deadline = ContinuousClock.now + .seconds(2)
        while !gate.entered && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(gate.entered)
        let networkURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/browser-platform/delayed-image.png"))
        let network = try XCTUnwrap(browser.exportImage(networkURL, tab: tab, page: nil, submit: { data, _ in received.append(data) }))
        let admitted = ContinuousClock.now + .seconds(3)
        while browser.imageHTTP == nil && ContinuousClock.now < admitted { await Task.yield() }
        XCTAssertNotNil(browser.imageHTTP, "also exercise an admitted URLSession request, not just a permission prompt")
        browser.beginVaultLock()
        XCTAssertTrue(waiting.isCancelled)
        gate.open(); await waiting.value; await network.value
        XCTAssertTrue(network.isCancelled)
        XCTAssertEqual(received, [png], "no second write to Photos or the pasteboard after lock")
        XCTAssertNil(browser.exportImage(image, tab: tab, page: nil, submit: { _, _ in XCTFail("locked browser submitted external data") }))
        _ = await browser.finishVaultLock()
    }
}
