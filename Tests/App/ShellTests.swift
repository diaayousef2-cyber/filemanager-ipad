import SwiftUI
import XCTest
@testable import FileManager
import FileManagerCore

/// The shell's own rules: corners, settings search, appearance, passcode entry, toasts, storage, parked documents.
@MainActor final class ShellTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    // MARK: Corners

    func testBarsLeaveRoomOnlyWhereTheyReachACorner() {
        let window = CGSize(width: 1024, height: 768)
        func room(_ bar: CGRect, leading: CGFloat? = 38, trailing: CGFloat? = 38) -> CornerRoom {
            CornerRoom.of(bar: bar, window: window, leading: leading, trailing: trailing, middle: 51)
        }
        XCTAssertEqual(room(CGRect(x: 0, y: 24, width: 1024, height: 54)), CornerRoom(leading: 68, trailing: 68))
        XCTAssertEqual(room(CGRect(x: 160, y: 24, width: 704, height: 54)), CornerRoom(), "a sheet in the middle has its whole bar")
        XCTAssertEqual(room(CGRect(x: 0, y: 200, width: 1024, height: 54)), CornerRoom())
        XCTAssertEqual(room(CGRect(x: 0, y: 24, width: 1024, height: 54), trailing: nil), CornerRoom(leading: 68, trailing: 0), "no gap hints at a lock that is not shown")
        XCTAssertEqual(room(CGRect(x: 40, y: 24, width: 984, height: 54), trailing: nil).leading, 28)
    }

    /// The + of the browser stands at the end of a bar with these rooms, directly left of the lock and clear of it, and leaves room
    /// for at least one tab at every width a window can have.
    func testTheEndOfABarStandsLeftOfTheLockAtEveryWidth() {
        for width in stride(from: CGFloat(320), through: 1376, by: 8) {
            let bar = CGRect(x: 0, y: 24, width: width, height: 54), window = CGSize(width: width, height: 800)
            let locked = CornerRoom.of(bar: bar, window: window, leading: 38, trailing: 38, middle: 51)
            let end = width - max(Design.Space.m, locked.trailing), lock = width - 38 - Corners.size / 2
            XCTAssertLessThanOrEqual(end, lock)
            XCTAssertLessThanOrEqual(lock - end, 12, "beside the lock, not somewhere in the bar")
            // Tabs, sessions, downloads and + as in the strip.
            let others: CGFloat = width >= BrowserView.roomy ? 3 : width >= 400 ? 2 : 1, step = Design.Size.touch + Design.Space.xs
            XCTAssertGreaterThanOrEqual(end - max(Design.Space.m, locked.leading) - others * step, 72)
            let open = CornerRoom.of(bar: bar, window: window, leading: 38, trailing: nil, middle: 51)
            XCTAssertEqual(open.trailing, 0, "without a lock it moves into the corner")
        }
    }

    func testPanelsWithUnsavedWorkAskBeforeACornerLeavesThem() {
        let registry = PanelRegistry()
        var asked: [String] = [], left: [String] = [], went = false
        var answer: (() -> Void)?
        registry.opened(.init(id: UUID(), unsaved: false, ask: { _ in asked.append("outer") }, leave: { left.append("outer") }))
        registry.opened(.init(id: UUID(), unsaved: true, ask: { next in asked.append("inner"); answer = next }, leave: { left.append("inner") }))
        registry.leaveAll { went = true }
        XCTAssertEqual(asked, ["inner"]); XCTAssertFalse(went); XCTAssertTrue(left.isEmpty)
        answer?()
        XCTAssertTrue(went); XCTAssertEqual(left, ["outer"], "closing the outermost closes what lies on it")
        went = false; registry.leaveAll { went = true }; XCTAssertTrue(went)
    }

    // MARK: Settings

    func testSettingsSearchNeverHintsAtThePrivateLibrary() {
        XCTAssertEqual(Set(SettingsEntry.all.map(\.id)).count, SettingsEntry.all.count)
        for query in ["private", "passcode", "backup", "decoy", "lock", "library", "face", "second", "encryption", "restore"] {
            for entry in SettingsEntry.search(query, inLibrary: false) { XCTAssertFalse(entry.privateOnly || entry.page.privateOnly, "“\(query)” found \(entry.id)") }
        }
        XCTAssertTrue(SettingsEntry.search("passcode", inLibrary: true).contains { $0.id == "security.change" })
        XCTAssertEqual(SettingsEntry.search(" THUMB size", inLibrary: false).first?.id, "files.size")
        XCTAssertTrue(SettingsEntry.search("  ", inLibrary: true).isEmpty)
        XCTAssertEqual(SettingsEntry.search("touches", inLibrary: false).map(\.id), [SettingsEntry.touches]); XCTAssertNil(SettingsEntry.search("hardware", inLibrary: false).first?.opens)
    }

    func testStorageSummaryKeepsTheLargestFiles() {
        let kinds: [FileKind] = [.image, .video, .audio, .archive, .pdf, .text]
        let files = (0..<5_000).map { ExplorerEntry(id: "\($0)", name: "\($0)", kind: kinds[$0 % 6], size: Int64(($0 * 7_919) % 100_003), modified: .distantPast) }
        let folder = ExplorerEntry(id: "folder", name: "folder", kind: .folder, size: 1 << 40, modified: .distantPast)
        let summary = StorageSummary(files + [folder])
        XCTAssertEqual(summary.count, files.count); XCTAssertEqual(summary.bytes, files.reduce(Int64(0)) { $0 + $1.size })
        XCTAssertEqual(summary.largest.map(\.size), Array(files.map(\.size).sorted(by: >).prefix(StorageSummary.largestLimit)))
        XCTAssertEqual(summary.shares.first { $0.group == .documents }?.count, files.filter { $0.kind == .pdf || $0.kind == .text }.count)
        XCTAssertTrue(StorageSummary([ExplorerEntry]()).shares.isEmpty)
    }

    func testAppearanceIsKeptAndObserved() async throws {
        let name = "ShellTests." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.mode, .system); XCTAssertEqual(store.accent, .indigo)
        let changed = expectation(description: "a view reading the accent is told")
        withObservationTracking { _ = store.accent } onChange: { changed.fulfill() }
        store.accent = .teal; store.mode = .dark
        await fulfillment(of: [changed], timeout: 1)
        let again = AppearanceStore(defaults: defaults)
        XCTAssertEqual(again.accent, .teal); XCTAssertEqual(again.mode, .dark)
    }

    func testAccentsStayReadable() {
        func luminance(_ color: UIColor) -> Double {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: nil)
            func linear(_ c: CGFloat) -> Double { c <= 0.03928 ? Double(c) / 12.92 : pow((Double(c) + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(_ a: UIColor, _ b: UIColor) -> Double { let x = luminance(a), y = luminance(b); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
        for style in [UIUserInterfaceStyle.light, .dark] {
            for (level, needed) in [(UIAccessibilityContrast.normal, 4.5), (.high, 7.0)] {
                let traits = UITraitCollection { $0.userInterfaceStyle = style; $0.accessibilityContrast = level }
                let ink = UIColor(Design.detailInk).resolvedColor(with: traits)
                for background in AppBackground.allCases {
                    for ground in [background.shades.canvas, background.shades.panel, background.shades.inset] {
                        XCTAssertGreaterThanOrEqual(contrast(ink, ground.resolvedColor(with: traits)), needed,
                                                    "Supporting copy on \(background), \(style.rawValue)/\(level.rawValue)")
                    }
                }
                for accent in AccentChoice.allCases {
                    let color = accent.uiColor.resolvedColor(with: traits)
                    // On the app's own pages and cards, whichever background is chosen; the system's gray is under none of its text.
                    for background in AppBackground.allCases {
                        for (place, ground) in [("page", background.shades.canvas), ("card", background.shades.panel)] {
                            let ratio = contrast(color, ground.resolvedColor(with: traits))
                            XCTAssertGreaterThanOrEqual((ratio * 100).rounded() / 100, needed, "\(accent) as text on the \(place) of \(background), \(style.rawValue)/\(level.rawValue)")
                        }
                    }
                    // Only bold words and symbols stand on it, which need 3:1. One color cannot be 4.5:1 both on a dark page and under white.
                    XCTAssertGreaterThanOrEqual(contrast(color, UIColor(Design.onAccent).resolvedColor(with: traits)), 3, "\(accent) under text")
                }
            }
        }
    }

    func testDownloadSettingsOnlyAnimatesAnActualTransfer() {
        var summary = DownloadSummary()
        XCTAssertNil(SettingsDownloadActivity(summary).label)
        XCTAssertFalse(SettingsDownloadActivity(summary).running)
        summary.count = 2
        XCTAssertEqual(SettingsDownloadActivity(summary).label, "Queued")
        XCTAssertFalse(SettingsDownloadActivity(summary).running)
        summary.problems = 1
        XCTAssertEqual(SettingsDownloadActivity(summary).label, "Needs Attention")
        XCTAssertFalse(SettingsDownloadActivity(summary).running)
        summary.running = 1
        XCTAssertEqual(SettingsDownloadActivity(summary).label, "Needs Attention")
        XCTAssertTrue(SettingsDownloadActivity(summary).running)
        summary.problems = 0
        XCTAssertEqual(SettingsDownloadActivity(summary).label, "Downloading")
    }

    // MARK: Passcode entry

    func testSixthDigitSubmitsUnlessALongerPasscodeIsKnown() throws {
        let name = "ShellTests." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(PasscodeEntry.choosing, PasscodeEntry(maximum: 6, submitsAt: 6))
        XCTAssertEqual(PasscodeEntry.existing(refused: false, defaults: defaults).submitsAt, 6)
        XCTAssertNil(PasscodeEntry.existing(refused: true, defaults: defaults).submitsAt, "a longer passcode can be typed after the first refusal")
        PasscodeEntry.accepted(digits: 6, defaults: defaults)
        XCTAssertEqual(PasscodeEntry.existing(refused: false, defaults: defaults).submitsAt, 6)
        PasscodeEntry.accepted(digits: 9, defaults: defaults)
        XCTAssertNil(PasscodeEntry.existing(refused: false, defaults: defaults).submitsAt)
    }

    // MARK: Feedback and motion

    func testNewestToastWinsAndUndoRunsOnce() {
        let center = ToastCenter()
        var undone = 0
        let first = center.show(Toast(text: "Moved", actionTitle: "Undo") { undone += 1 })
        center.current?.action?(); XCTAssertEqual(undone, 1)
        let second = center.show(Toast(text: "Saving", progress: 0))
        center.dismiss(first); XCTAssertEqual(center.current?.id, second, "an old toast's timer leaves the new one alone")
        center.update(second, progress: 0.5, text: "Half"); XCTAssertEqual(center.current?.progress, 0.5); XCTAssertEqual(center.current?.text, "Half")
        center.dismiss(); XCTAssertNil(center.current)
    }

    func testGestureArithmeticStaysWithinItsLimits() {
        XCTAssertEqual(Design.Motion.relative(500, over: 0), 0); XCTAssertEqual(Design.Motion.relative(-90_000, over: 10), -30)
        XCTAssertLessThan(Design.Motion.resisted(10_000), 64); XCTAssertEqual(Design.Motion.resisted(-40), -Design.Motion.resisted(40))
    }

    // MARK: Leaving a document for the browser

    func testBrowserCornerKeepsTheOpenDocumentAndItsDraft() async throws {
        let model = AppModel.testing(root); await model.start()
        try await model.publicStore.createText("saved", path: "Documents/Note.txt")
        var entry = ExplorerEntry(id: "Documents/Note.txt", name: "Note.txt", kind: .text, size: 5, modified: .distantPast, publicPath: "Documents/Note.txt")
        entry.publicIdentity = PublicFileIdentity.read(try model.publicStore.fileURL("Documents/Note.txt"))
        model.presentPreview(try await model.open(entry), state: PreviewWorkspace())
        model.previewWorkspace.note = "draft"
        model.openBrowser()
        XCTAssertEqual(model.destination, .browser); XCTAssertNil(model.opened)
        model.leaveBrowser()
        XCTAssertEqual(model.destination, .files)
        for _ in 0..<100 where model.opened == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.opened?.entry.id, entry.id); XCTAssertEqual(model.previewWorkspace.note, "draft")
        // The file went away meanwhile: its unsaved text is saved, not dropped.
        model.openBrowser()
        try FileManager.default.removeItem(at: model.publicStore.fileURL("Documents/Note.txt"))
        model.leaveBrowser()
        let rescued = try model.publicStore.fileURL("Documents/Recovered Note.txt")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: rescued.path) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try String(contentsOf: rescued, encoding: .utf8), "draft")
    }

    func testLockSealsADocumentWaitingBehindTheBrowser() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        try await model.vault.createText(name: "Secret.txt", text: "original", parent: nil)
        let item = try await model.vault.list(parent: nil)[0]
        model.presentPreview(try await model.open(AppModel.entry(item)), state: PreviewWorkspace())
        model.previewWorkspace.note = "unsaved"
        model.openBrowser(); XCTAssertNil(model.opened)
        model.lock(); XCTAssertNil(model.parkedDocument, "nothing private stays on the locked surface")
        try await model.unlock("2468")
        XCTAssertEqual(model.destination, .browser); XCTAssertEqual(model.parkedDocument?.preview.note, "unsaved")
        model.leaveBrowser()
        for _ in 0..<100 where model.opened == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.opened?.entry.vaultID, item.id); XCTAssertEqual(model.previewWorkspace.note, "unsaved")
        model.closePreview(); model.lock(); await model.pendingLock?.value
    }

    /// The time asleep counts toward the lock timeout; `systemUptime` would not have counted it.
    func testLockTimeoutUsesTimeThatRunsDuringSleep() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        model.privacyTimeout = .minute
        model.sceneBackground()
        let start = try XCTUnwrap(model.inactiveSince)
        XCTAssertEqual(start, MonotonicTime.now, accuracy: 2)
        model.inactiveSince = start - 61
        await model.becomeActive()
        XCTAssertFalse(model.inVault)
    }
}
