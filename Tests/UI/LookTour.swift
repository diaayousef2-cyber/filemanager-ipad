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
        if search.waitForExistence(timeout: 4) { search.tap(); search.typeText("cover"); shoot("settings search"); search.typeText("xyz"); shoot("settings search nothing") } else { print("TOUR missing settings search") }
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
    func testKeysAndCorners() {
        show(); dark()
        key(",", .command); print("TOUR Settings key", app.navigationBars["Settings"].waitForExistence(timeout: 5) ? "opens the app's Settings" : "DOES NOT OPEN THE APP'S SETTINGS"); shoot("settings key")
        if app.state != .runningForeground { app.activate(); settle() }
        key("1", .command)
        key("k", .command); wait(1); app.typeText("mount"); key(.escape); wait(1)
        print("TOUR escape in the palette", app.textFields["palette.query"].exists ? "DOES NOT CLOSE IT" : "closes it"); shoot("palette after escape")
        if app.textFields["palette.query"].exists { leave() }
        func corner(_ name: String) {
            wait(1.5)
            let button = app.buttons["explorer.browser"].firstMatch, frame = button.exists ? button.frame : .zero, screen = app.frame
            print("TOUR corner", name, "\(frame) in \(screen)", button.exists && frame.midX < 80 && frame.midY < 90 ? "right" : "WRONG"); shoot("corner " + name)
        }
        corner("landscape")
        XCUIDevice.shared.orientation = .portrait; corner("portrait"); XCUIDevice.shared.orientation = .landscapeLeft; corner("landscape again")
        key("k", .command); XCUIDevice.shared.orientation = .portrait; corner("sheet and keyboard portrait"); XCUIDevice.shared.orientation = .landscapeRight; corner("sheet and keyboard landscape"); key(.escape); key(.escape)
        open("Films"); find("item.Clip 1.mp4").tap(); wait(2)
        XCUIDevice.shared.orientation = .portrait; showBars(); corner("player portrait"); XCUIDevice.shared.orientation = .landscapeLeft; showBars(); corner("player landscape")
        XCUIDevice.shared.press(.home); wait(2); app.activate(); wait(1); showBars(); corner("player after another app")
        showBars(); tap("player.queue"); wait(1); shoot("up next before escape"); key(.escape); wait(1)
        print("TOUR escape in Up Next", app.navigationBars["Up Next"].exists ? "DOES NOT CLOSE IT" : "closes it", app.buttons["player.close"].exists ? "" : "AND THE PLAYER IS GONE OR ITS BARS HIDDEN"); shoot("up next after escape")
    }
    /// Downloads with much and with nothing in them, and the panel that adds some.
    func testDownloads() {
        show(["--look-ui-busy"]); dark()
        tap("downloads.badge"); wait(3); shoot("downloads"); tap("downloads.add"); wait(1); shoot("add downloads"); leave(); dismissPopover()
        dark(false); tap("downloads.badge"); shoot("downloads light"); dismissPopover()
        show(); dark(); tap("explorer.browser"); wait(2); key("l", [.command, .option]); wait(1); shoot("downloads empty")
        tap("downloads.add"); wait(1); shoot("add downloads from the browser"); leave()
    }
    /// Text at an accessibility size.
    func testLargeText() {
        show(["--look-ui-busy", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]); dark(false)
        shoot("large text my files"); tap("downloads.badge"); wait(1); shoot("large text downloads"); dismissPopover()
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
        key("1", .command); open("Pictures")
        menu("Landscape 1.jpg", "Add to Album…"); shoot("add to album"); leave()
        menu("Landscape 1.jpg", "Picture", "Choose Picture…"); wait(2); shoot("thumbnail editor"); leave(); leave()
        menu("Landscape 1.jpg", "Copy & Move", "Move To…"); wait(1); shoot("move to"); leave()
        menu("Landscape 1.jpg", "Get Info"); wait(1); shoot("get info"); leave()
        menu("Holiday 2026", "Folder Picture…"); wait(1); shoot("folder picture"); leave()
        tap("pictureGroups.open"); shoot("picture groups"); leave()
        tap("explorer.view"); shoot("view options"); dismissPopover()
        key("k", .command); shoot("command palette"); app.typeText("mount"); wait(1); shoot("command palette results"); key(.escape); key(.escape)
        key("2", .command); shoot("recently deleted")
    }
    func testWork() {
        show(["--look-ui-busy"]); dark(); wait(4)
        shoot("working my files")
        tap("operations.open"); wait(1); shoot("operations"); leave()
        tap("downloads.badge"); wait(5); shoot("downloads")
        app.descendants(matching: .any)["download.row"].firstMatch.press(forDuration: 1.1); settle()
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
        open("Films"); shoot("films"); find("item.Clip 1.mp4").tap(); wait(2); showBars(); shoot("player")
        tap("player.more"); shoot("player menu"); dismissPopover()
        showBars(); tap("player.queue"); shoot("up next"); leave()
        showBars(); tap("player.picture"); wait(1); shoot("player as picture")
        // Slowly to the right edge and back, for the recording: the blue area grows out of the edge.
        let picture = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.75)), edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.5))
        picture.press(forDuration: 0.4, thenDragTo: edge, withVelocity: 260, thenHoldForDuration: 1.6); wait(1.5); shoot("player docked")
    }
    /// The private library's screens with a made-up passcode.
    func testUnlock() {
        show(); dark()
        for name in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] { open(name); key("1", .command) }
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
}
