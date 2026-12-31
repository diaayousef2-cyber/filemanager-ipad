import XCTest

/// Every screen of the app but the browser's own, with a library worth looking at, for the UI pass. The first two show
/// the explorer and Settings; run them alone for an early look.
@MainActor final class LookTour: TourCase {
    /// `still`: endless movement rests, or every tap would wait for it.
    private func show(_ more: [String] = [], still: Bool = true) {
        start(["--look-ui-fixture"] + (still ? ["--still-ui"] : []) + more); app.launch()
        if !find("item.Pictures").ready { print("TOUR the example library did not open") }
        // Albums and counts arrive a moment after the folders.
        RunLoop.current.run(until: Date().addingTimeInterval(5))
    }
    private func dark(_ on: Bool = true) { XCUIDevice.shared.appearance = on ? .dark : .light; settle() }
    private func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    /// - Parameter steps: a submenu and what is in it, or one action.
    private func menu(_ item: String, _ steps: String...) {
        find("item." + item).press(forDuration: 1.1); settle()
        for step in steps {
            let button = app.buttons[step].firstMatch
            if button.waitForExistence(timeout: 4), button.isHittable { button.tap(); settle() } else { print("TOUR missing menu", step); dismissPopover(); return }
        }
    }

    /// The panel of downloads, from the button in the bar. The bar can hold a copy of it that is not on screen.
    private func openDownloads() {
        let title = app.navigationBars["Downloads"].firstMatch, badges = app.buttons.matching(identifier: "downloads.badge")
        for _ in 0..<3 where !title.exists {
            _ = badges.firstMatch.waitForExistence(timeout: 6)
            if let badge = badges.allElementsBoundByIndex.first(where: { $0.isHittable }) { badge.tap() }
            _ = title.waitForExistence(timeout: 6)
        }
        print("TOUR downloads", title.exists ? "opened" : "DID NOT OPEN"); settle()
    }

    /// Few taps and long looks, with everything moving, for the recording.
    func testMotion() {
        show(["--look-ui-busy"], still: false); dark(); wait(7); shoot("moving my files")
        app.descendants(matching: .any)["operations.open"].firstMatch.tap(); wait(6); shoot("moving operations")
    }
    func testEarly() {
        show(); dark()
        shoot("my files dark")
        XCUIDevice.shared.orientation = .portrait; shoot("my files portrait"); XCUIDevice.shared.orientation = .landscapeLeft; settle()
        open("Pictures"); shoot("pictures dark"); open("Holiday 2026"); shoot("holiday dark")
        key("1", .command); open("Projects"); shoot("projects dark")
        key("1", .command); open("Empty folder"); shoot("empty folder dark")
        key("1", .command); open("Documents"); key("2", [.command, .control]); shoot("documents list dark"); key("1", .command); shoot("my files list dark")
        key("1", [.command, .control])
        tap("playlists.open"); shoot("albums dark")
        key("1", .command); tap("place.settings"); shoot("settings dark")
        dark(false); shoot("settings light")
        key("[", .command); shoot("my files light"); open("Pictures"); shoot("pictures light")
        tap("explorer.select"); find("item.Holiday 2026").tap(); find("item.Landscape 1.jpg").tap(); find("item.Landscape 2.jpg").tap(); shoot("selecting light")
        tap("explorer.done")
        find("item.Holiday 2026").press(forDuration: 1.1); shoot("folder menu light"); dismissPopover()
    }
    /// Tile sizes with full folders in the first row, and what a drag shows: look at the recording.
    func testTilesAndDrags() {
        show(); dark(); open("Pictures")
        for _ in 0..<7 { app.typeKey("=", modifierFlags: .command) }; wait(1); shoot("largest tiles")
        for _ in 0..<11 { app.typeKey("-", modifierFlags: .command) }; wait(1); shoot("smallest tiles")
        for _ in 0..<4 { app.typeKey("=", modifierFlags: .command) }; wait(1)
        let photo = app.descendants(matching: .any)["item.Landscape 3.jpg"].firstMatch
        guard photo.waitForExistence(timeout: 5) else { print("TOUR missing photo to drag"); return }
        func drag(_ x: CGFloat, _ y: CGFloat) {
            photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.9, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)), withVelocity: 300, thenHoldForDuration: 2.2); wait(1.2)
        }
        drag(0.5, 0.05); shoot("after a drag to the top bar")
        let other = app.descendants(matching: .any)["item.Landscape 6.jpg"].firstMatch
        if other.exists { photo.press(forDuration: 0.9, thenDragTo: other, withVelocity: 250, thenHoldForDuration: 1.8); wait(1.5); shoot("after arranging by hand") }
        drag(0.985, 0.5); wait(2); shoot("after a drag to the right side")
        // Leaving select mode with two taps beside the items.
        key("1", .command); open("Films"); tap("explorer.select"); find("item.Clip 1.mp4").tap(); shoot("selecting one")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.88)).doubleTap(); settle(); shoot("select mode left")
    }
    func testSettings() {
        show(); dark()
        tap("place.settings")
        for page in ["appearance", "files", "playback", "downloads", "storage", "duplicates"] {
            tap("settings." + page); wait(1.5); shoot("settings " + page); key("[", .command)
        }
        tap("settings.diagnostics"); wait(1); shoot("settings device"); key("[", .command)
        let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: 4) { search.tap(); search.typeText("folder"); shoot("settings search"); search.typeText("xyz"); shoot("settings search nothing") } else { print("TOUR missing settings search") }
    }
    /// Back stands beside the browser button on every pushed page, and leads back.
    func testBack() {
        show(); dark(); XCUIDevice.shared.orientation = .landscapeLeft
        tap("place.settings")
        func check(_ page: String) {
            let back = app.buttons["page.back"].firstMatch, browser = app.buttons["explorer.browser"].firstMatch
            print("TOUR back", page, back.waitForExistence(timeout: 4) ? "shown" : "NOT SHOWN", back.exists && back.isHittable ? "can be tapped" : "CANNOT BE TAPPED",
                  "back", back.exists ? "\(back.frame)" : "-", "browser", browser.exists ? "\(browser.frame)" : "-")
        }
        check("settings")
        for page in ["appearance", "files", "playback", "downloads", "storage", "duplicates"] {
            tap("settings." + page); check(page); tap("page.back")
            if !app.descendants(matching: .any)["settings.files"].firstMatch.waitForExistence(timeout: 4) { print("TOUR back did not lead to Settings from", page) }
        }
        XCUIDevice.shared.orientation = .portrait; settle(); check("settings portrait"); shoot("settings portrait")
        tap("settings.playback"); check("playback portrait"); shoot("playback portrait"); tap("page.back")
        tap("page.back"); XCUIDevice.shared.orientation = .landscapeLeft
        if !find("item.Pictures").ready { print("TOUR back did not leave Settings") }
        // From the left edge.
        tap("place.settings"); wait(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.001, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))); wait(1.5)
        print("TOUR swipe from the edge", app.descendants(matching: .any)["item.Pictures"].firstMatch.exists ? "leaves Settings" : "DOES NOT LEAVE SETTINGS")
    }
    /// The keys that open and close, and the corner button after turning with a player and with a sheet open.
    /// From the owner's iPad, 25 December: two fingers on the icons of a folder, the tab strip pulled past its ends, and the
    /// folder that stands still as the browser closes. How things move is in the recording.
    func testReported() {
        show(); dark()
        for (index, folder) in ["", "Pictures", "Pictures/Holiday 2026", "Documents", "Films"].enumerated() {
            // Spread over a photo or film it opens as a floating picture, which would lie over the next folder.
            if index > 0 { app.terminate(); show(); dark() }
            for part in folder.split(separator: "/") { open(String(part)) }
            let list = app.collectionViews.firstMatch
            guard list.waitForExistence(timeout: 5) else { print("TOUR missing the list of", folder); continue }
            list.pinch(withScale: 2.2, velocity: 1.5); list.pinch(withScale: 0.3, velocity: -1.5); list.pinch(withScale: 1.6, velocity: 1)
            print("TOUR pinch in", folder.isEmpty ? "My Files" : folder, app.state == .runningForeground ? "goes on" : "STOPS THE APP", app.buttons["explorer.done"].exists ? "AND SELECTS" : ""); shoot("pinched " + folder.replacingOccurrences(of: "/", with: " "))
        }
        app.terminate(); show(); dark(); open("Pictures"); shoot("count beside the path")
        let title = app.staticTexts["Pictures"].firstMatch, before = title.frame
        tap("explorer.browser"); wait(2)
        let strip = app.scrollViews["browser.tabStrip"].firstMatch, add = app.buttons["browser.newTab"].firstMatch
        func pull(_ from: Double, _ to: Double) {
            strip.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5)).press(forDuration: 0.01, thenDragTo: strip.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5)), withVelocity: 500, thenHoldForDuration: 1); wait(1)
        }
        add.tap(); add.tap(); wait(1); shoot("three tabs"); pull(0.2, 0.7); pull(0.8, 0.3); shoot("three tabs pulled")
        for _ in 0..<13 { add.tap() }
        wait(1); shoot("many tabs at the end"); pull(0.8, 0.2); pull(0.15, 0.6); shoot("many tabs in the middle")
        for _ in 0..<5 { pull(0.1, 0.95) }
        shoot("many tabs at the start"); dark(false); shoot("many tabs light"); dark()
        tap("browser.files"); let after = title.waitForExistence(timeout: 5) ? title.frame : .zero
        print("TOUR title before and after the browser", before, after, abs(before.minY - after.minY) < 0.6 ? "same place" : "MOVED"); shoot("back from the browser")
    }
    /// The name of a folder and the type of its files in the bar while the list scrolls, in both directions of the iPad.
    func testTitles() {
        show(); dark()
        for folder in ["Pictures", "Projects", "Documents"] {
            open(folder); let list = app.collectionViews.firstMatch, files = app.descendants(matching: .any)["explorer.files"].firstMatch
            for _ in 0..<5 { app.typeKey("=", modifierFlags: .command) }
            for turned in [UIDeviceOrientation.landscapeLeft, .portrait] {
                XCUIDevice.shared.orientation = turned; settle()
                for step in 1...3 {
                    list.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.75)).press(forDuration: 0.02, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.35))); wait(1)
                    let name = app.navigationBars.staticTexts[folder].firstMatch
                    print("TOUR title", folder, turned == .portrait ? "portrait" : "landscape", step, name.exists ? "\(name.frame)" : "-", files.exists ? files.label + " \(files.frame)" : "no type")
                    shoot("title \(folder) \(turned == .portrait ? "portrait" : "landscape") \(step)")
                }
            }
            XCUIDevice.shared.orientation = .landscapeLeft; key("1", .command)
        }
    }
    /// A tab carried along the row and out of it (see the recording), and the open tab in the middle of many, scrolled to both ends.
    func testTabs() {
        show(); dark(); tap("explorer.browser"); wait(2)
        let add = app.buttons["browser.newTab"].firstMatch, tabs = app.buttons.matching(identifier: "browser.tab"), strip = app.scrollViews["browser.tabStrip"].firstMatch
        for _ in 0..<4 { add.tap() }
        wait(1)
        func carry(_ x: Double, _ y: Double) {
            tabs.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.8, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)), withVelocity: 260, thenHoldForDuration: 2.5); wait(1.2)
        }
        carry(0.75, 0.065); shoot("carried along the row"); carry(0.5, 0.24); shoot("carried out and let go")
        for _ in 0..<11 { add.tap() }
        wait(1)
        func pull(_ from: Double, _ to: Double) {
            strip.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5)).press(forDuration: 0.01, thenDragTo: strip.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5)), withVelocity: 400, thenHoldForDuration: 0.6); wait(1)
        }
        pull(0.2, 0.7); strip.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5)).tap(); wait(1); shoot("open tab in the middle")
        for step in 1...3 { pull(0.2, 0.55); shoot("open tab to the right \(step)") }
        for step in 1...6 { pull(0.7, 0.35); shoot("open tab to the left \(step)") }
        dark(false); shoot("tabs light")
    }
    /// Pinning and unpinning, with few tabs and with many. How the tab goes to its place is in the recording.
    func testPins() {
        show(); dark(); tap("explorer.browser"); wait(2)
        let add = app.buttons["browser.newTab"].firstMatch, tabs = app.buttons.matching(identifier: "browser.tab"), circles = app.buttons.matching(identifier: "browser.pinnedTab")
        func turn(_ tab: XCUIElement, _ name: String) {
            guard tab.waitForExistence(timeout: 4) else { print("TOUR missing tab to", name); return }
            tab.press(forDuration: 1); wait(1); tap("tabMenu.pin"); wait(1.5)
            print("TOUR", name, "circles", circles.count, "tabs", tabs.count); shoot(name)
        }
        add.tap(); add.tap(); wait(1)
        turn(tabs.element(boundBy: 1), "pin the second of three"); turn(tabs.element(boundBy: 1), "pin the last"); turn(circles.element(boundBy: 0), "unpin the first circle"); turn(circles.element(boundBy: 0), "unpin the only circle")
        for _ in 0..<12 { add.tap() }
        wait(1); turn(tabs.element(boundBy: tabs.count - 1), "pin the last of many"); turn(circles.element(boundBy: 0), "unpin before many")
    }
    /// The sessions of the browser: letters with numbers, a symbol and an emoji.
    func testSessions() {
        show(); dark(); tap("explorer.browser"); wait(2); shoot("one session")
        func manage() { tap("browser.sessions"); app.buttons["Manage Sessions"].firstMatch.tap(); wait(1.5) }
        func add(_ name: String, _ kind: String?, _ pick: String? = nil) {
            // Each new session opens at once, and the panel goes.
            manage(); tap("browser.newSession"); wait(0.8); app.typeText(name)
            if let kind { app.segmentedControls.buttons[kind].firstMatch.tap(); wait(0.8); if let pick { app.buttons[pick].firstMatch.tap(); wait(0.5) } }
            shoot("new session " + (kind ?? "letter")); app.buttons["Create Session"].firstMatch.tap(); wait(1)
        }
        add("Evening", nil); add("عمل", nil); add("علوم", nil); add("Shop", "Icon", "cart"); add("Pets", "Emoji", "🦊")
        manage(); shoot("sessions"); dark(false); shoot("sessions light"); dark(); leave(); wait(1)
        shoot("session sign"); tap("browser.sessions"); wait(1); shoot("sessions menu"); dismissPopover()
    }
    /// Escape closes a panel, once or pressed twice, and never leaves an empty one standing.
    func testEscape() {
        show(); dark()
        func check(_ name: String, _ presses: Int, typed: String? = nil, turned: Bool = false, open: () -> Void) {
            open(); wait(1.5)
            if turned { XCUIDevice.shared.orientation = .portrait; wait(1.5); XCUIDevice.shared.orientation = .landscapeLeft; wait(1.5) }
            if let typed { app.typeText(typed); wait(0.5) }
            for _ in 0..<presses { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
            wait(3)
            let panel = app.navigationBars["Command Palette"].exists || app.navigationBars["Picture Groups"].exists, free = app.buttons["explorer.view"].isHittable
            print("TOUR escape", name, panel ? "DOES NOT CLOSE IT" : "closes it", free ? "" : panel ? "" : "BUT SOMETHING STANDS IN FRONT")
            shoot("escape " + name)
            if panel || !free { app.terminate(); show(); dark() }
        }
        let palette = { self.key("k", .command) }
        check("groups once", 1) { tap("pictureGroups.open") }
        check("palette once", 1, open: palette)
        check("palette twice", 2, open: palette)
        check("palette typed", 1, typed: "mount", open: palette)
        check("palette turned twice", 2, turned: true, open: palette)
    }
    func testKeysAndCorners() {
        show(); dark()
        key(",", [.command, .option]); print("TOUR Settings key", app.navigationBars["Settings"].waitForExistence(timeout: 5) ? "opens the app's Settings" : "DOES NOT OPEN THE APP'S SETTINGS"); shoot("settings key")
        // The iPad's Settings may have come up instead, and the two are both "in front" for a moment.
        app.terminate(); show(); dark()
        // Tapped with the Command key held, a folder is chosen, not opened, and the title counts it.
        XCUIElement.perform(withKeyModifiers: .command) { app.descendants(matching: .any)["item.Music"].firstMatch.tap() }
        wait(2); print("TOUR command tap", app.staticTexts["1 Selected"].exists ? "counts it" : app.staticTexts["0 Selected"].exists ? "COUNTS NOTHING" : "opened it"); shoot("command tap")
        if app.buttons["explorer.done"].exists { tap("explorer.done") }
        key("1", .command); wait(1)
        key("k", .command); wait(1); app.typeText("mount"); key(.escape); wait(1)
        print("TOUR escape in the palette", app.textFields["palette.query"].exists ? "DOES NOT CLOSE IT" : "closes it"); shoot("palette after escape")
        if app.textFields["palette.query"].exists { leave(); wait(1) }
        func closePalette() { if app.navigationBars["Command Palette"].exists { leave(); wait(1) } }
        func corner(_ name: String) {
            wait(1.5)
            let button = app.buttons["explorer.browser"].firstMatch, frame = button.exists ? button.frame : .zero, screen = app.frame
            print("TOUR corner", name, "\(frame) in \(screen)", button.exists && frame.midX < 80 && frame.midY < 90 ? "right" : "WRONG"); shoot("corner " + name)
        }
        corner("landscape")
        XCUIDevice.shared.orientation = .portrait; corner("portrait"); XCUIDevice.shared.orientation = .landscapeLeft; corner("landscape again")
        key("k", .command); XCUIDevice.shared.orientation = .portrait; corner("sheet and keyboard portrait"); XCUIDevice.shared.orientation = .landscapeRight; corner("sheet and keyboard landscape"); XCUIDevice.shared.orientation = .landscapeLeft; key(.escape); closePalette()
        open("Films"); find("item.Clip 1.mp4").tap(); wait(2)
        XCUIDevice.shared.orientation = .portrait; showBars(); corner("player portrait"); XCUIDevice.shared.orientation = .landscapeLeft; showBars(); corner("player landscape")
        XCUIDevice.shared.press(.home); wait(2); app.activate(); wait(1); showBars(); corner("player after another app")
        pause(); tap("player.queue"); wait(1); shoot("up next before escape"); key(.escape); wait(1)
        print("TOUR escape in Up Next", app.navigationBars["Up Next"].exists ? "DOES NOT CLOSE IT" : "closes it", app.buttons["player.close"].exists ? "" : "AND THE PLAYER IS GONE OR ITS BARS HIDDEN"); shoot("up next after escape")
    }
    /// Downloads with much and with nothing in them, and the panel that adds some.
    func testDownloads() {
        show(["--look-ui-busy"]); dark()
        wait(3)
        openDownloads()
        wait(3); shoot("downloads"); tap("downloads.add"); wait(1); shoot("add downloads"); leave(); dismissPopover()
        dark(false); openDownloads(); shoot("downloads light"); dismissPopover()
        show(); dark(); tap("explorer.browser"); wait(2); key("l", [.command, .option]); wait(1); shoot("downloads empty")
        tap("downloads.add"); wait(1); shoot("add downloads from the browser"); leave()
    }
    /// Text at an accessibility size.
    func testLargeText() {
        show(["--look-ui-busy", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]); dark(false)
        shoot("large text my files"); openDownloads(); wait(1); shoot("large text downloads"); dismissPopover()
        open("Pictures"); shoot("large text pictures"); key("1", .command)
        tap("place.settings"); shoot("large text settings"); tap("settings.playback"); shoot("large text playback")
    }
    func testAlbumsAndPickers() {
        show(); dark()
        tap("playlists.open"); open("Best of summer"); shoot("album")
        tap("explorer.add"); shoot("album add menu")
        let add = app.buttons["Add Files…"].firstMatch
        if add.waitForExistence(timeout: 4) { add.tap(); wait(2); shoot("picker nothing chosen") } else { print("TOUR missing Add Files") }
        find("album.file.Films").tap(); settle(); find("album.file.Clip 1.mp4").tap(); find("album.file.Clip 2.mp4").tap(); shoot("picker chosen")
        dark(false); shoot("picker chosen light"); dark(); leave(); leave()
        tap("album.options"); let settings = app.buttons["Album Settings…"].firstMatch
        if settings.waitForExistence(timeout: 4) { settings.tap(); shoot("album settings"); leave() } else { dismissPopover() }
        tap("playlists.open"); open("Not filled yet"); shoot("album empty")
    }
    /// The panels of a photo's menu. In two parts: on the simulator each of them can take a minute.
    func testPhotoPanels() {
        show(); dark(); open("Pictures")
        menu("Landscape 1.jpg", "Add to Album…"); shoot("add to album"); leave()
        menu("Landscape 1.jpg", "Picture", "Choose Picture…"); wait(2); shoot("thumbnail editor"); leave(); leave()
        tap("pictureGroups.open"); shoot("picture groups"); leave()
        tap("explorer.view"); shoot("view options"); dismissPopover()
    }
    func testFilePanels() {
        show(); dark(); open("Pictures")
        menu("Landscape 1.jpg", "Copy & Move", "Move To…"); wait(1); shoot("move to"); leave()
        menu("Landscape 1.jpg", "Get Info"); wait(1); shoot("get info"); leave()
    }
    func testFolderPictureAndPalette() {
        show(); dark(); open("Pictures")
        menu("Holiday 2026", "Picture", "Choose Folder Picture…"); wait(1); shoot("folder picture"); leave()
        key("k", .command); shoot("command palette"); app.typeText("mount"); wait(1); shoot("command palette results"); key(.escape); key(.escape)
        key("2", .command); shoot("recently deleted")
    }
    func testWork() {
        show(["--look-ui-busy"]); dark(); wait(4)
        shoot("working my files")
        tap("operations.open"); wait(1); shoot("operations"); leave()
        openDownloads(); wait(5); shoot("downloads")
        find("download.row").press(forDuration: 1.1); settle()
        let details = app.buttons["Details"].firstMatch
        if details.waitForExistence(timeout: 4) { details.tap(); wait(4); shoot("download details"); key("[", .command) } else { print("TOUR missing download details"); dismissPopover() }
        tap("downloads.add"); shoot("add downloads"); leave()
        dismissPopover(); dark(false); shoot("working light")
    }
    func testViewers() {
        show(); dark()
        open("Documents"); find("item.Notes.txt").tap(); wait(1.5); shoot("text viewer"); leave()
        open("Invoices"); find("item.Invoice 2031.pdf").tap(); wait(2); shoot("pdf viewer"); leave()
        key("1", .command); open("Archive"); find("item.Old website.zip").tap(); wait(1.5); shoot("archive that cannot be read"); leave()
        key("1", .command); open("Music"); shoot("music folder"); find("item.Evening song 1.wav").tap(); wait(2); shoot("music player"); closePlayer()
        key("1", .command); open("Pictures"); find("item.Landscape 1.jpg").tap(); wait(2); shoot("photo viewer"); closePlayer()
    }
    func testPlayers() {
        show(); dark()
        open("Films"); shoot("films"); find("item.Clip 1.mp4").tap(); wait(2); pause(); shoot("player")
        tap("player.more"); wait(1); shoot("player menu"); dismissPopover()
        showBars(); tap("player.queue"); wait(1); shoot("up next"); dismissPopover()
        pause(); tap("player.picture"); wait(1); shoot("player as picture")
        // Slowly to the right edge and back, for the recording: the blue area grows out of the edge.
        let picture = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)), edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.5))
        picture.press(forDuration: 0.4, thenDragTo: edge, withVelocity: 260, thenHoldForDuration: 1.6); wait(1.5); shoot("player docked")
    }
    /// The private library's screens with a made-up passcode.
    func testUnlock() {
        show(); dark()
        // By the button: a held Command key brings up the list of shortcuts, and an app that is not in front forgets the folders.
        for name in ["Projects", "Pictures", "Documents", "Projects"] { open(name); tap("Parent folder") }
        open("Downloads")
        wait(1); shoot("passcode new")
        for digit in "2580" { tap("passcode.key.\(digit)") }
        tap("passcode.submit"); shoot("passcode again")
        for digit in "2580" { tap("passcode.key.\(digit)") }
        tap("passcode.submit"); wait(4); shoot("private library")
        tap("place.settings"); shoot("settings private")
        tap("settings.security"); wait(1); shoot("security"); key("[", .command)
        tap("settings.backup"); wait(1); shoot("backup"); key("[", .command); key("[", .command)
        tap("library.lock"); wait(1); shoot("locked")
    }
    /// The ground of the tab row in both looks, over the start page and over a page, and the overview's end.
    func testTabRow() {
        show(); tap("explorer.browser"); wait(2)
        let add = app.buttons["browser.newTab"].firstMatch
        add.tap(); add.tap(); wait(1); shoot("tab row light")
        app.descendants(matching: .any)["browser.addressLabel"].firstMatch.tap(); wait(0.5)
        app.typeText("http://127.0.0.1:8765/browser-platform/article\n"); wait(4); shoot("tab row light over a page"); dark(); shoot("tab row dark over a page")
        // The moment a card is chosen, + is tapped: no touch may be lost.
        add.press(forDuration: 0.8); wait(1.5); shoot("tab overview")
        let before = add.value as? String ?? "", card = app.buttons.matching(identifier: "overview.card").firstMatch
        if card.waitForExistence(timeout: 6) { card.tap() }
        _ = app.descendants(matching: .any)["browser.overview"].waitForNonExistence(timeout: 6)
        add.tap(); wait(1.5)
        print("TOUR + right after the overview", before, "then", add.value as? String ?? "-"); shoot("new tab right after the overview")
    }
    /// Empty and failed states: they unfold and then stand still. The recording shows both.
    func testStates() {
        show(still: false); dark(); open("Empty folder"); shoot("state empty folder")
        // Not with Command-1: the simulator goes on holding Command, and the next tap chooses.
        tap("Parent folder"); open("Archive"); find("item.Old website.zip").tap(); wait(1.5); shoot("state archive"); leave(); tap("Parent folder")
        tap("playlists.open"); open("Not filled yet"); shoot("state empty album"); tap("playlists.open")
        tap("pictureGroups.open"); wait(1); shoot("state no picture groups"); leave()
        dark(false); open("Empty folder"); shoot("state empty folder light")
    }
    /// A download that finishes while something else is on screen says so once, with a way to it.
    func testDownloadLanded() {
        show(); dark(); tap("explorer.browser"); wait(2); key("l", [.command, .option]); wait(1); tap("downloads.add"); wait(1)
        find("downloads.add.text").tap(); app.typeText("http://127.0.0.1:8765/dl/file?size=9000000&slow=1500000&key=landed&name=Trail%20map.pdf"); settle()
        shoot("download to add"); tap("downloads.add.confirm"); settle(); dismissPopover()
        let note = app.staticTexts["Saved “Trail map.pdf”"].firstMatch
        print("TOUR finished download", note.waitForExistence(timeout: 25) ? "is told" : "IS NOT TOLD"); shoot("download finished")
        if app.buttons["Show"].firstMatch.exists { app.buttons["Show"].firstMatch.tap(); wait(2); shoot("finished download in its folder") }
    }
    /// Backup & Recovery before the first backup, and how it looks at the largest text.
    func testBackup() {
        show(); dark()
        for name in ["Projects", "Pictures", "Documents", "Projects"] { open(name); tap("Parent folder") }
        open("Downloads")
        for _ in 0..<2 { for digit in "2580" { tap("passcode.key.\(digit)") }; tap("passcode.submit"); wait(1) }
        wait(4); tap("place.settings"); shoot("settings with the last backup")
        tap("settings.backup"); wait(1); shoot("backup never made"); dark(false); shoot("backup never made light")
        key("[", .command); let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: 4) { search.tap(); search.typeText("backup"); shoot("settings search backup") }
    }
}
