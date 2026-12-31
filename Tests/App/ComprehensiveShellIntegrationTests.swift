import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Window-level workflows. Two AppModels share one real AppCenter; a new center with the same
/// temporary store stands for relaunch. No account, network service or installed library is used.
@MainActor final class ComprehensiveShellIntegrationTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shell-" + UUID().uuidString)
    }
    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testHiddenFilesPreferenceUpdatesBothOpenWindowsAndSurvivesAColdCenter() async throws {
        let defaults = UserDefaults.standard, key = "showHiddenFiles", prior = defaults.object(forKey: key)
        defer { if let prior { defaults.set(prior, forKey: key) } else { defaults.removeObject(forKey: key) } }
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        let path = "Documents/.trip-index", publicPath = "Documents/trip.txt"
        // Write in the disposable store as an outside Files provider would, not through the app's validated name prompt.
        let docs = try a.publicStore.fileURL("Documents")
        try Data("index".utf8).write(to: docs.appendingPathComponent(".trip-index"))
        try Data("plan".utf8).write(to: docs.appendingPathComponent("trip.txt"))
        a.showHiddenFiles = false
        a.openStandardFolder("Documents"); b.openStandardFolder("Documents")
        try await a.settled(); try await b.settled()
        for model in [a, b] {
            XCTAssertNotNil(model.listing.entry(publicPath))
            XCTAssertNil(model.listing.entry(path))
        }
        b.showHiddenFiles = true
        try await a.settled(); try await b.settled()
        for model in [a, b] { XCTAssertNotNil(model.listing.entry(path), "the setting must update already-open sibling listings") }
        let cold = AppModel.testing(root)
        await cold.start(); cold.openStandardFolder("Documents"); try await cold.settled()
        XCTAssertTrue(cold.showHiddenFiles)
        XCTAssertNotNil(cold.listing.entry(path))
        cold.showHiddenFiles = false; try await cold.settled()
        XCTAssertNil(cold.listing.entry(path))
        XCTAssertEqual(try Data(contentsOf: docs.appendingPathComponent(".trip-index")), Data("index".utf8))
    }

    func testClosedChildFolderAndMissingDocumentRestoreToNearestParentWithoutAffectingSibling() async throws {
        let main = AppModel.testing(root), next = AppModel(center: main.center)
        await main.start(); main.openStandardFolder("Pictures"); try await main.settled()
        _ = try await main.publicStore.createFolderPublication("Still Here", in: "Documents")
        let saved = WindowPlace(folder: "Documents/Still Here/Removed", document: "Documents/Still Here/Removed/gone.txt", browsing: true)
        next.arrival = .back(saved)
        await next.arrive()
        XCTAssertEqual(next.destination, .browser)
        XCTAssertEqual(next.placeToRemember.folder, "Documents/Still Here")
        XCTAssertNil(next.opened); XCTAssertNil(next.parkedDocument)
        next.leaveBrowser(); try await next.settled()
        XCTAssertEqual(next.destination, .files)
        XCTAssertEqual(next.breadcrumbs.last?.publicPath, "Documents/Still Here")
        XCTAssertEqual(main.breadcrumbs.last?.publicPath, "Pictures")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try main.publicStore.fileURL("Documents/Still Here/Removed").path))
    }

    func testTwoWindowsKeepSeparateEditorsWithTheSameFilenameThroughBackgroundAndRecovery() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        let cases = [(a, "Documents", "original A", "edited in window A"),
                     (b, "Projects", "original B", "edited in window B")]
        for (model, folder, original, draft) in cases {
            let saved = try await model.publicStore.savePublication(Data(original.utf8), named: "agenda.txt", in: folder)
            let entry = ExplorerEntry(id: saved.path, name: "agenda.txt", kind: .text, size: Int64(original.utf8.count),
                                      modified: .distantPast, publicPath: saved.path, publicIdentity: saved.identity)
            model.presentPreview(try await model.open(entry))
            model.previewWorkspace.note = draft
        }
        // One editor is on screen; the other one is parked. A checkpoint needs both.
        b.openBrowser()
        XCTAssertNil(b.opened); XCTAssertNotNil(b.parkedDocument); XCTAssertNotNil(a.opened)
        a.center.keepUnsavedTexts(); await a.center.unsavedSave?.value
        let checkpoint = a.center.support.appendingPathComponent("Unsaved Text.json")
        let record = try XCTUnwrap(UnsavedTexts.load(checkpoint))
        XCTAssertEqual(record.texts.count, 2)
        for (_, folder, _, draft) in cases {
            XCTAssertTrue(record.texts.contains(.init(path: folder + "/agenda.txt", text: draft)))
        }
        let cold = AppModel.testing(root)
        await cold.start(); await cold.center.rescues?.value; await cold.center.unsavedSave?.value
        for (_, folder, original, draft) in cases {
            let first = try cold.publicStore.fileURL(folder + "/agenda.txt")
            let recovered = try cold.publicStore.fileURL(folder + "/Recovered agenda.txt")
            XCTAssertEqual(try Data(contentsOf: first), Data(original.utf8))
            XCTAssertEqual(try Data(contentsOf: recovered), Data(draft.utf8), "recovery must preserve the window's own folder")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path))
        a.closePreview()
    }

    func testOpeningSettingsFromNarrowBrowserChangesOnlyThatWindowsFocusAndKeepsItsTrashContext() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        a.show(.trash); a.roomForTwo = true
        a.openBeside(.browser, leading: false); a.roomForTwo = false
        b.openSettings(.appearance)
        XCTAssertTrue(a.browserTakesKeys); XCTAssertFalse(a.showsFiles)
        a.openSettings(.files)
        XCTAssertEqual(a.settingsPage, .files); XCTAssertTrue(a.settingsShown)
        XCTAssertTrue(a.showsFiles); XCTAssertFalse(a.browserTakesKeys)
        XCTAssertEqual(a.destination, .trash)
        XCTAssertEqual(b.settingsPage, .appearance); XCTAssertTrue(b.settingsShown); XCTAssertNil(b.beside)
        a.roomForTwo = true
        XCTAssertTrue(a.bothShown)
        a.endBeside(keeping: .files)
        XCTAssertEqual(a.destination, .trash); XCTAssertNil(a.beside)
        XCTAssertTrue(b.settingsShown); XCTAssertEqual(b.settingsPage, .appearance)
    }

    func testDecliningNestedUnsavedPanelsThenConfirmingBothNavigatesOnlyAfterAllAnswers() async {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        let outer = UUID(), inner = UUID()
        var confirmOuter: (() -> Void)?, confirmInner: (() -> Void)?
        var events: [String] = []
        a.corners.panels.opened(.init(id: outer, unsaved: true, ask: { events.append("outer?"); confirmOuter = $0 }, leave: { events.append("closed outer") }))
        a.corners.panels.opened(.init(id: inner, unsaved: true, ask: { events.append("inner?"); confirmInner = $0 }, leave: { events.append("closed inner") }))
        a.leavePanels { XCTFail("cancelled attempt navigated") }
        XCTAssertEqual(events, ["inner?"]); XCTAssertNil(confirmOuter)
        confirmInner = nil // Keep Editing: the confirmation does not run its discard closure.
        XCTAssertFalse(a.corners.panels.isEmpty); XCTAssertEqual(a.destination, .files)
        b.openSettings(.appearance)
        a.leavePanels { a.openBrowser(); events.append("navigated") }
        confirmInner?()
        XCTAssertEqual(events, ["inner?", "inner?", "outer?"])
        XCTAssertEqual(a.destination, .files)
        confirmOuter?()
        XCTAssertEqual(events, ["inner?", "inner?", "outer?", "closed outer", "navigated"])
        XCTAssertTrue(a.corners.panels.isEmpty); XCTAssertEqual(a.destination, .browser)
        XCTAssertTrue(b.settingsShown); XCTAssertEqual(b.settingsPage, .appearance)
    }

    func testAppearanceFallbacksAndResetToAutomaticActuallyUpdateBothWindowsAndTheirColdSettings() throws {
        let name = "ComprehensiveShell." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("retired", forKey: AppearanceStore.modeKey)
        defaults.set("unknown", forKey: AppearanceStore.accentKey)
        defaults.set("old-background", forKey: AppearanceStore.backgroundKey)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.mode, .system); XCTAssertEqual(store.accent, .indigo); XCTAssertEqual(store.background, .standard)
        let windows = [UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1133)),
                       UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 744))]
        store.mode = .dark; store.accent = .teal; store.background = .black
        for window in windows {
            store.dress(window)
            XCTAssertEqual(window.overrideUserInterfaceStyle, .dark)
            XCTAssertEqual(window.tintColor, AccentChoice.teal.uiColor)
        }
        var reopened = AppearanceStore(defaults: defaults)
        XCTAssertEqual(reopened.background, .black)
        reopened.mode = .system
        for window in windows {
            reopened.dress(window)
            XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified, "Automatic releases the fixed dark override")
            XCTAssertEqual(window.tintColor, AccentChoice.teal.uiColor)
        }
        reopened = AppearanceStore(defaults: defaults)
        XCTAssertEqual(reopened.mode, .system)
        XCTAssertEqual(reopened.background, .black); XCTAssertEqual(reopened.accent, .teal)
    }

    func testFailedOperationFromClosedSceneOffersReviewInRemainingWindowNotAnUndo() async throws {
        let origin = AppModel.testing(root), survivor = AppModel(center: origin.center)
        await origin.start(); await survivor.start()
        survivor.used(); origin.center.close(origin)
        let job = FileJob(title: "Synthetic copy", symbol: "doc.on.doc", privateLibrary: false, weight: .light)
        job.fail("one.txt", FMError.conflict)
        origin.announce(job, "Copied one item", symbol: "doc", undo: UUID())
        let notice = try XCTUnwrap(survivor.toasts.current)
        XCTAssertEqual(notice.actionTitle, "Review")
        XCTAssertFalse(survivor.operationsShown)
        let review = try XCTUnwrap(notice.action)
        review()
        XCTAssertTrue(survivor.operationsShown); XCTAssertFalse(origin.operationsShown)
        XCTAssertEqual(job.failures.map(\.name), ["one.txt"])
        survivor.openBrowser()
        XCTAssertFalse(survivor.operationsShown)
        XCTAssertEqual(survivor.destination, .browser)
    }

    func testPublicClearFinishedCannotRemoveAPausedResumeActionOrAnotherRealmsFailure() async {
        let center = OperationCenter()
        let pub = FileJob(title: "Public task", symbol: "doc", privateLibrary: false, weight: .light)
        let other = FileJob(title: "Other task", symbol: "doc", privateLibrary: true, weight: .light)
        let paused = FileJob(title: "Paused task", symbol: "doc", privateLibrary: false, weight: .heavy)
        paused.crossingID = UUID(); paused.markPaused(); center.list(paused)
        var requestedResume = 0
        paused.resumeAction = { requestedResume += 1 }
        center.start(pub, body: { $0.step("item", done: 1, of: 1) }, ended: { _, _ in })
        center.start(other, body: { job in job.fail("b.txt", FMError.conflict) }, ended: { _, _ in })
        await pub.finished(); await other.finished()
        XCTAssertEqual(pub.state, .finished); XCTAssertEqual(other.state, .failed)
        center.clearFinished(privately: false)
        XCTAssertEqual(Set(center.jobs.map(\.id)), [other.id, paused.id])
        center.clearFinished(privately: true)
        XCTAssertEqual(center.jobs.map(\.id), [paused.id])
        XCTAssertEqual(center.paused.first?.id, paused.id)
        XCTAssertNotNil(paused.pausedRecoveryHint)
        center.paused.first?.resumeAction?()
        XCTAssertEqual(requestedResume, 1)
    }
}
