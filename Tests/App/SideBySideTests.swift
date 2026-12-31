import XCTest
import FileManagerCore
@testable import FileManager

/// Files and the browser beside each other in one window.
@MainActor final class SideBySideTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testOpensChangesSidesAndCloses() async throws {
        let model = AppModel.testing(root); await model.start()
        model.openBeside(.browser, leading: false)
        XCTAssertNil(model.beside, "no room was measured for both")
        model.roomForTwo = true
        model.openStandardFolder("Documents"); try await model.settled()
        let folder = model.breadcrumbs
        model.openBeside(.browser, leading: false)
        XCTAssertEqual(model.beside, ScreenSplit(leading: .files, used: .browser))
        XCTAssertEqual(model.destination, .files); XCTAssertTrue(model.showsBrowser); XCTAssertFalse(model.explorerInFront)
        model.useBeside(.files); XCTAssertTrue(model.explorerInFront)
        // Its own button dropped at the other side.
        model.openBeside(.browser, leading: true)
        XCTAssertEqual(model.beside?.leading, .browser)
        XCTAssertTrue(model.bothShown)
        // What leads to one of them does not close the other.
        model.openBrowser(); XCTAssertEqual(model.beside?.used, .browser); model.show(.browser); XCTAssertNotNil(model.beside)
        model.leaveBrowser(); XCTAssertEqual(model.beside?.used, .files); XCTAssertEqual(model.breadcrumbs, folder)
        // Too narrow for a while: the one used last, then both again.
        model.roomForTwo = false; XCTAssertTrue(model.showsFiles); XCTAssertFalse(model.showsBrowser)
        model.openBrowser(); XCTAssertTrue(model.showsBrowser); XCTAssertFalse(model.showsFiles)
        // What shows a place of Files brings them forward.
        model.show(.trash); XCTAssertTrue(model.showsFiles); model.openBrowser()
        model.goBack(); XCTAssertTrue(model.showsFiles); XCTAssertEqual(model.breadcrumbs, folder); model.openBrowser()
        model.openSettings(); XCTAssertTrue(model.showsFiles); XCTAssertTrue(model.settingsShown); model.openBrowser()
        model.roomForTwo = true; XCTAssertTrue(model.showsBrowser && model.showsFiles)
        // Only the browser is left, then Files as they were.
        model.endBeside(keeping: .browser)
        XCTAssertNil(model.beside); XCTAssertEqual(model.destination, .browser)
        model.openBeside(.files, leading: true)
        XCTAssertEqual(model.beside?.leading, .files); XCTAssertEqual(model.destination, .files); XCTAssertEqual(model.breadcrumbs, folder)
        model.endBeside(keeping: .files)
        XCTAssertNil(model.beside); XCTAssertEqual(model.destination, .files); XCTAssertEqual(model.breadcrumbs, folder, "closing the browser beside it leaves the folder alone")
    }

    private func measured(_ model: AppModel) {
        model.stage.space = (StageRect(x: 0, y: 0, width: 1210, height: 834), StageRect(x: 0, y: 24, width: 1210, height: 790)); model.roomForTwo = true
    }
    private func picture(_ model: AppModel) -> UUID { let id = UUID(); model.stage.apply { $0.openPicture(id) }; return id }

    func testTheEdgeOfAVideoMovesOnlyTheScreenBesideIt() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage, film = picture(model)
        model.openBeside(.browser, leading: false)
        stage.dock(film, side: .trailing); stage.setDock(.trailing, size: 0.3)
        func widths() throws -> (files: Double, browser: Double) {
            let split = try XCTUnwrap(model.beside), width = stage.layout(stage.state, full: stage.space!.full, safe: stage.space!.safe).content.width
            return (split.width(of: .files, in: width), split.width(of: .browser, in: width))
        }
        let before = try widths()
        stage.resizeDock(.trailing, to: 0.25)
        XCTAssertEqual(try widths().files, before.files, accuracy: 1.5); XCTAssertGreaterThan(try widths().browser, before.browser + 50)
        stage.resizeDock(.trailing, to: 0.75)
        XCTAssertGreaterThanOrEqual(try widths().files, 340); XCTAssertGreaterThanOrEqual(try widths().browser, 340, "both keep their least width")
        XCTAssertEqual(try widths().files, before.files, accuracy: 1.5, "also when it is pushed as far as it goes")
        let far = try XCTUnwrap(stage.held(beside: .trailing)); XCTAssertEqual(far.screen, .files)
        stage.putDockAway(.trailing, held: far)
        XCTAssertEqual(try widths().files, far.width, accuracy: 1.5)
        XCTAssertNotNil(model.beside)
    }

    func testAFourthTakesThePlaceOfOneOfThree() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage, film = picture(model), next = picture(model)
        stage.dock(film, side: .leading)
        XCTAssertNil(stage.replacement(at: CGPoint(x: 1200, y: 400), for: next), "two leave room")
        model.openBeside(.browser, leading: false)
        XCTAssertTrue(stage.snapsFull(except: next)); XCTAssertFalse(stage.snapsFull(except: film))
        XCTAssertEqual(stage.replacement(at: CGPoint(x: 5, y: 400), for: next)?.target, .picture(film))
        XCTAssertEqual(stage.replacement(at: CGPoint(x: 1205, y: 400), for: next)?.target, .screen(.browser))
        let files = try XCTUnwrap(stage.replacement(at: CGPoint(x: 600, y: 5), for: next))
        XCTAssertEqual(files.target, .screen(.files)); XCTAssertEqual(files.frame.minX, 484, accuracy: 1)
        // The one in the middle: the new picture stands there, beside the film.
        stage.snap(next, .over(files))
        XCTAssertNil(model.beside); XCTAssertEqual(model.destination, .browser)
        XCTAssertEqual(stage.state.docked(.leading).map(\.id), [film, next])
        let layout = stage.layout(stage.state, full: stage.space!.full, safe: stage.space!.safe)
        XCTAssertEqual(layout.frames[next]?.height, 834); XCTAssertGreaterThan(try XCTUnwrap(layout.frames[next]?.x), 380)
        // Files again, in the place of a picture.
        let taken = try XCTUnwrap(model.replaced(byScreenAt: CGPoint(x: 600, y: 400), below: 110))
        XCTAssertEqual(taken.target, .picture(next))
        model.stand(.files, .over(taken))
        XCTAssertEqual(model.beside?.leading, .files); XCTAssertEqual(model.beside?.used, .files); XCTAssertEqual(stage.state.docked(.leading).map(\.id), [film])
        XCTAssertGreaterThan(stage.layout(stage.state, full: stage.space!.full, safe: stage.space!.safe).content.width, 680)
    }

    func testAFilmBetweenFilesAndTheBrowser() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage, film = picture(model), next = picture(model)
        XCTAssertNil(stage.splitter()); XCTAssertFalse(stage.offers(.middle, for: film))
        model.openBeside(.browser, leading: false)
        XCTAssertEqual(try XCTUnwrap(stage.splitter()).x, 605)
        func layout(_ state: StageState? = nil) -> StageLayout { stage.layout(state ?? stage.state, full: stage.space!.full, safe: stage.space!.safe) }
        let bounds = stage.space!.full
        XCTAssertEqual(stage.plan(for: film, at: CGPoint(x: 612, y: 400), layout: layout(), bounds: bounds), .middle)
        XCTAssertNil(stage.plan(for: film, at: CGPoint(x: 612, y: 40), layout: layout(), bounds: bounds), "not in the bars")
        XCTAssertNil(stage.plan(for: film, at: CGPoint(x: 700, y: 400), layout: layout(), bounds: bounds))
        // Everything moves before it is let go, and goes back.
        XCTAssertTrue(stage.show(.middle, for: film))
        XCTAssertNotNil(layout(stage.preview.state).between); XCTAssertTrue(stage.state.docked(.middle).isEmpty)
        stage.endPreview(); XCTAssertNil(stage.preview.state)
        stage.snap(film, .middle)
        let between = try XCTUnwrap(layout().between), panes = stage.screens(in: layout()).map(\.frame)
        XCTAssertEqual(panes[0].maxX, between.minX, accuracy: 0.01); XCTAssertEqual(panes[1].minX, between.maxX, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(panes[0].width, 340); XCTAssertGreaterThanOrEqual(panes[1].width, 340); XCTAssertNil(stage.splitter())
        // Each of its edges moves only what lies at both sides of it.
        let right = try XCTUnwrap(stage.held(beside: .middle, handle: .trailing)); XCTAssertEqual(right.screen, .files)
        stage.resizeDock(.middle, to: 0.3, held: right)
        XCTAssertEqual(stage.screens(in: layout())[0].frame, panes[0]); XCTAssertGreaterThan(stage.screens(in: layout())[1].frame.width, panes[1].width + 50)
        let left = try XCTUnwrap(stage.held(beside: .middle, handle: .leading)), browser = stage.screens(in: layout())[1].frame
        XCTAssertEqual(left.screen, .browser); stage.resizeDock(.middle, to: 0.25, held: left)
        XCTAssertEqual(stage.screens(in: layout())[1].frame.minX, browser.minX, accuracy: 1.5); XCTAssertGreaterThan(stage.screens(in: layout())[0].frame.width, panes[0].width + 30)
        // A fourth: the browser gives its place, the film stays beside it.
        let taken = try XCTUnwrap(stage.replacement(at: CGPoint(x: 1205, y: 400), for: next)); XCTAssertEqual(taken.target, .screen(.browser))
        let before = stage.state
        XCTAssertTrue(stage.show(.over(taken), for: next)); XCTAssertTrue(stage.preview.keepsApp); XCTAssertEqual(stage.state, before); stage.endPreview()
        stage.snap(next, .over(taken))
        XCTAssertNil(model.beside); XCTAssertEqual(stage.state.docked(.trailing).map(\.id), [film, next]); XCTAssertEqual(model.destination, .files)
    }
    func testTheMiddleGoesToTheSideOfTheScreenThatCloses() async throws {
        for closing in [ScreenSplit.Screen.files, .browser] {
            let model = AppModel.testing(root); await model.start(); measured(model)
            let film = picture(model)
            model.openBeside(.browser, leading: false); model.stage.snap(film, .middle)
            model.endBeside(keeping: closing.other)
            XCTAssertEqual(model.stage.state.window(film)?.mode, .shown(.docked(closing == .files ? .leading : .trailing)))
        }
    }
    func testWhereADraggedFileGoes() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage
        func file(_ x: CGFloat, _ y: CGFloat) -> SnapPlan? { stage.filePlan(at: CGPoint(x: x, y: y)) }
        XCTAssertNil(file(5, 400), "nothing is dragged")
        model.draggedEntries = [ExplorerEntry(id: "Projects/film.mp4", name: "film.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/film.mp4")]
        XCTAssertEqual(file(5, 400), .place(.dock(.leading, .max))); XCTAssertEqual(file(1200, 400), .place(.dock(.trailing, .max))); XCTAssertNil(file(600, 400))
        model.openBeside(.browser, leading: false)
        XCTAssertEqual(file(1200, 400), .place(.dock(.trailing, .max)), "the side next to the browser"); XCTAssertTrue(stage.catchesFile(at: CGPoint(x: 1200, y: 400)))
        XCTAssertEqual(file(600, 400), .middle); XCTAssertEqual(file(630, 400), .middle); XCTAssertNil(file(560, 400), "beside the splitter the list goes on"); XCTAssertNil(file(700, 400))
        XCTAssertFalse(stage.catchesFile(at: CGPoint(x: 5, y: 400)), "the list's own"); XCTAssertEqual(file(5, 400), .place(.dock(.leading, .max)))
        XCTAssertNil(file(200, 60), "over the bar"); XCTAssertEqual(file(200, 830), .place(.dock(.bottom, .max))); XCTAssertNil(file(200, 780))
        XCTAssertTrue(stage.fileDrag(at: CGPoint(x: 600, y: 400))); XCTAssertNil(stage.preview.state, "it only passes")
        try await Task.sleep(for: .milliseconds(600)); XCTAssertNotNil(stage.preview.state)
        XCTAssertTrue(stage.fileDrag(at: CGPoint(x: 1200, y: 400))); XCTAssertEqual(stage.preview.landing, .window(StagePreview.slot, .trailing), "then it follows at once")
        XCTAssertFalse(stage.fileDrag(at: CGPoint(x: 800, y: 400))); XCTAssertNil(stage.preview.state)
        // The system takes back a file whose place was shown: it goes there all the same. One that had left does not.
        stage.finishShownDrop(); XCTAssertFalse(stage.dropHeld)
        XCTAssertTrue(stage.fileDrag(at: CGPoint(x: 600, y: 400))); try await Task.sleep(for: .milliseconds(600))
        stage.finishShownDrop(); XCTAssertTrue(stage.dropHeld); XCTAssertNotNil(stage.preview.state)
        stage.clearDrop(); XCTAssertNil(stage.preview.state)
        // With three there: in the place of one.
        stage.snap(picture(model), .place(.dock(.trailing, 0)))
        guard case .over(let taken)? = file(20, 400) else { return XCTFail("replaces") }; XCTAssertEqual(taken.target, .screen(.files))
        model.draggedEntries = []
    }

    func testAPictureReplacesAPictureAndTheBrowser() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage, film = picture(model), next = picture(model)
        model.openBeside(.browser, leading: false); stage.dock(film, side: .leading)
        let place = try XCTUnwrap(stage.dockedPicture(at: CGPoint(x: 100, y: 400))?.frame)
        stage.snap(next, .over(try XCTUnwrap(stage.dockedPicture(at: CGPoint(x: 100, y: 400)))))
        XCTAssertEqual(stage.dockedPicture(at: CGPoint(x: 100, y: 400)), SnapReplacement(target: .picture(next), frame: place))
        XCTAssertNotNil(model.beside, "Files and the browser stay")
        // Back from the shelf it does not become a fourth.
        stage.restore(film); XCTAssertEqual(stage.state.window(film)?.mode, .shown(.floating))
        // The menu of a picture replaces too.
        stage.dock(film, side: .trailing)
        XCTAssertNil(model.beside); XCTAssertEqual(model.destination, .files); XCTAssertEqual(stage.state.docked(.trailing).map(\.id), [film])
        // Files and two pictures: the browser takes the place of one of them.
        let over = try XCTUnwrap(model.replaced(byScreenAt: CGPoint(x: 50, y: 500), below: 110)); XCTAssertEqual(over.target, .picture(next))
        model.stand(.browser, .over(over))
        XCTAssertEqual(model.beside?.leading, .browser); XCTAssertTrue(stage.state.docked(.leading).isEmpty); XCTAssertEqual(stage.state.docked(.trailing).map(\.id), [film])
    }

    func testStaysWhenTheLibraryLocksAndOpens() async throws {
        let model = AppModel.testing(root); await model.start()
        model.roomForTwo = true
        try await model.openTestVault()
        model.openBeside(.browser, leading: true)
        let split = try XCTUnwrap(model.beside)
        XCTAssertTrue(model.activeBrowser === model.privateBrowser)
        model.lock()
        XCTAssertFalse(model.inVault); XCTAssertNil(model.privateBrowser)
        XCTAssertEqual(model.beside, split); XCTAssertTrue(model.activeBrowser === model.browser, "both show My Files now")
        await model.pendingLock?.value
        try await model.unlock("2468")
        XCTAssertEqual(model.beside, split); XCTAssertTrue(model.destination.explorer); XCTAssertTrue(model.activeBrowser === model.privateBrowser)
        // Closed in the library, it stays closed.
        model.endBeside(keeping: .browser); XCTAssertEqual(model.destination, .browser)
        model.lock(); await model.pendingLock?.value
        XCTAssertNil(model.beside)
        // My Files were left in the browser: with both open, they come back as Files beside it.
        model.show(.browser); try await model.unlock("2468")
        model.openBeside(.files, leading: true); model.lock(); await model.pendingLock?.value
        XCTAssertNotNil(model.beside); XCTAssertTrue(model.destination.explorer)
    }

    func testNotOverThePasscodeScreenOrADocument() async throws {
        let model = AppModel.testing(root); await model.start()
        model.roomForTwo = true
        model.unlockPrompt = true; model.openBeside(.browser, leading: false); XCTAssertNil(model.beside)
        model.unlockPrompt = false
        try await model.publicStore.createText("text", path: "Documents/Note.txt")
        var entry = ExplorerEntry(id: "Documents/Note.txt", name: "Note.txt", kind: .text, size: 4, modified: .distantPast, publicPath: "Documents/Note.txt")
        entry.publicIdentity = PublicFileIdentity.read(try model.publicStore.fileURL("Documents/Note.txt"))
        model.presentPreview(try await model.open(entry))
        model.openBeside(.browser, leading: false); XCTAssertNil(model.beside)
        model.closePreview(); model.openBeside(.browser, leading: false); XCTAssertNotNil(model.beside)
    }

    // MARK: Carried

    /// Where everything stands, as it is shown now.
    private func standing(_ model: AppModel) -> (screens: [SnapReplacement], pictures: [UUID: StageRect]) {
        let stage = model.stage, space = stage.space!, shown = stage.preview.state
        let layout = stage.layout(shown ?? stage.state, full: space.full, safe: space.safe, preview: shown != nil)
        return (stage.screens(in: layout, as: stage.preview.screens ?? model.arrangement), layout.frames)
    }

    /// The same steps for the same number.
    private struct Steps: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state &* 0x2545_F491_4F6C_DD1D }
    }

    func testWhereACarriedScreenGoes() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        func plan(_ screen: ScreenSplit.Screen, _ x: CGFloat, _ y: CGFloat, now: AppModel.ScreenPlan? = nil) -> AppModel.ScreenPlan? { model.screenPlan(for: screen, at: CGPoint(x: x, y: y), now: now) }
        XCTAssertNil(plan(.browser, 100, 60), "still in its corner"); XCTAssertNil(plan(.browser, 600, 400), "between the halves")
        XCTAssertEqual(plan(.browser, 100, 400), .beside(leading: true)); XCTAssertEqual(plan(.browser, 1100, 400), .beside(leading: false))
        XCTAssertNil(plan(.browser, 700, 400)); XCTAssertEqual(plan(.browser, 700, 400, now: .beside(leading: false)), .beside(leading: false), "what is shown holds on")
        // Beside each other: to the other side, also along the bars, or away.
        model.openBeside(.browser, leading: false)
        XCTAssertNil(plan(.browser, 1100, 30), "it is there"); XCTAssertEqual(plan(.browser, 200, 30), .beside(leading: true)); XCTAssertEqual(plan(.files, 1100, 400), .beside(leading: false))
        XCTAssertEqual(plan(.files, 300, 820), .away); XCTAssertEqual(plan(.browser, 200, 820), .away); XCTAssertNil(plan(.files, 300, 700))
        model.endBeside(keeping: .files)
        // Too narrow for both.
        model.stage.space = (StageRect(x: 0, y: 0, width: 600, height: 834), StageRect(x: 0, y: 24, width: 600, height: 790)); model.roomForTwo = false
        XCTAssertNil(plan(.browser, 550, 400)); XCTAssertNil(model.show(.browser, .beside(leading: false))); XCTAssertNil(model.stage.preview.state)
    }

    /// With none to three pictures docked, everywhere: what is shown is what letting go makes, and taking it back leaves everything.
    func testLettingACarriedScreenGoMakesExactlyWhatWasShown() async throws {
        var seen: Set<String> = []
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        for seed in 1...400 {
            stage.preview.endCarrying(); model.endBeside(keeping: .files); if model.destination != .files { model.destination = .files }
            for window in stage.state.windows { stage.apply { $0.close(window.id) } }
            measured(model)
            var random = Steps(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15)
            let space = stage.space!, both = seed % 3 == 0, count = seed % 4
            if both { model.openBeside(.browser, leading: Bool.random(using: &random)); if Bool.random(using: &random) { model.beside?.setShare(0.35, in: 1210) } }
            var sides = both ? StageDockSide.allCases : [.leading, .trailing, .top, .bottom]; sides.shuffle(using: &random)
            for side in sides.prefix(count) { let id = picture(model); stage.apply { $0.place(id, at: .dock(side, .max)); $0.setDock(side, size: 0.22) } }
            if !both, Bool.random(using: &random) { model.destination = .browser }
            model.roomForTwo = ScreenSplit.fits(stage.room(stage.state))
            guard !both || model.roomForTwo else { continue }
            let screen: ScreenSplit.Screen = both ? (Bool.random(using: &random) ? .files : .browser) : model.arrangement.alone.other
            let before = standing(model), state = stage.state, arrangement = model.arrangement
            let point = CGPoint(x: CGFloat.random(in: 0...1210, using: &random), y: CGFloat.random(in: 0...834, using: &random))
            guard let plan = model.screenPlan(for: screen, at: point) else { continue }
            let name = "seed \(seed), \(count) docked, \(screen) \(plan)"
            guard let shown = model.show(screen, plan) else { XCTFail(name); continue }
            XCTAssertEqual(stage.state, state, name); XCTAssertEqual(model.arrangement, arrangement, "nothing is settled: " + name)
            if let split = shown.split { XCTAssertTrue(ScreenSplit.fits(StageLayout.make(stage.preview.state!, bounds: space.full, safe: space.safe, minimum: 140).room(in: space.safe)), name); XCTAssertEqual(split.used, screen, name) }
            let promised = standing(model)
            XCTAssertEqual(stage.landing(in: stage.layout(stage.preview.state!, full: space.full, safe: space.safe, preview: true))?.screen, plan == .away ? nil : screen, name)
            if seed % 5 == 0 {
                stage.preview.endCarrying()
                XCTAssertEqual(standing(model).screens, before.screens, name); XCTAssertEqual(standing(model).pictures, before.pictures, name); continue
            }
            model.stand(screen, plan)
            XCTAssertEqual(standing(model).screens, promised.screens, "while it is done: " + name)
            stage.preview.endCarrying()
            XCTAssertEqual(standing(model).screens, promised.screens, name); XCTAssertEqual(standing(model).pictures, promised.pictures, name)
            XCTAssertNil(stage.preview.landing); XCTAssertNil(stage.preview.state); XCTAssertFalse(stage.preview.carries)
            switch plan { case .beside: seen.insert(both ? "swap" : "beside"); case .over(let taken): if case .picture = taken.target { seen.insert("picture") } else { seen.insert("screen") }; case .away: seen.insert("away") }
        }
        XCTAssertEqual(seen, ["swap", "beside", "picture", "screen", "away"], "every way was walked")
    }

    func testAnotherGestureTakesThePreviewOver() async throws {
        let model = AppModel.testing(root); await model.start(); measured(model)
        let stage = model.stage, film = picture(model)
        XCTAssertNotNil(model.show(.browser, .beside(leading: true))); XCTAssertTrue(stage.preview.carries)
        XCTAssertTrue(stage.show(.place(.dock(.trailing, 0)), for: film)); XCTAssertNil(stage.preview.screens); XCTAssertEqual(stage.preview.landing, .window(film, .trailing))
        stage.endPreview(); XCTAssertNil(stage.preview.state); XCTAssertEqual(stage.preview.kept?.leading, .browser, "out of sight it keeps its place until the finger lifts")
        stage.preview.endCarrying(); XCTAssertNil(stage.preview.kept)
    }
}
