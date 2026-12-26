import XCTest

/// The main screens of finished areas.
@MainActor final class ScreenTour: TourCase {
    func testExplorer() {
        launch(["--workspace-ui-fixture"]); closePlayer()
        shoot("explorer root")
        key("k", .command); shoot("command palette"); key(.escape)
        open("Projects"); open("Workspace fixtures"); shoot("folder as icons")
        tap("explorer.view"); shoot("view options"); dismissPopover()
        key("2", [.command, .control]); shoot("folder as list")
        key("1", [.command, .control])
        tap("explorer.add"); shoot("add menu"); dismissPopover()
        find("item.Clip 1.mp4").press(forDuration: 1.1); shoot("item menu"); dismissPopover()
        tap("explorer.select"); find("item.Clip 1.mp4").tap(); find("item.Photo 1.png").tap(); shoot("selecting")
        tap("explorer.done")
        XCUIDevice.shared.appearance = .dark; shoot("folder dark")
        XCUIDevice.shared.orientation = .portrait; shoot("folder dark portrait")
    }
    func testViewersAndSettings() {
        launch(["--workspace-ui-fixture", "--viewer-ui-fixture"]); closePlayer()
        open("Projects"); open("Workspace fixtures")
        find("item.Photo 1.png").tap(); shoot("photo viewer"); leave()
        find("item.Viewer note.txt").tap(); shoot("text viewer"); leave()
        key("2", .command); shoot("recently deleted")
        key("1", .command); key(",", .command); shoot("settings")
        for page in ["Appearance", "Files", "Playback", "Downloads", "Storage"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", page)).firstMatch
            if row.waitForExistence(timeout: 4), row.isHittable { row.tap(); shoot("settings " + page.lowercased()); key("[", .command) } else { print("TOUR missing settings", page) }
        }
    }
    func testPlayers() {
        launch(["--workspace-ui-fixture"])
        shoot("player")
        tap("player.more"); shoot("player menu"); dismissPopover()
        tap("player.queue"); shoot("up next"); leave()
        showBars(); tap("frame.mode"); shoot("frame by frame"); tap("frame.mode")
        showBars(); tap("player.picture"); shoot("player as picture")
        XCUIDevice.shared.orientation = .portrait; shoot("player portrait")
    }
    func testAlbums() {
        launch(["--workspace-ui-fixture", "--album-ui-fixture"]); closePlayer()
        open("Pictures"); shoot("pictures and albums")
        key("1", .command); open("Albums"); shoot("albums")
    }
    func testBrowser() {
        start(["--browser-ui-fixture"])
        app.launchEnvironment["FM_BROWSER_URL"] = "http://127.0.0.1:8765/browser-platform/article"
        app.launch()
        _ = app.buttons["browser.files"].waitForExistence(timeout: 30); shoot("browser page")
        tap("browser.actions"); shoot("browser menu"); dismissPopover()
        tap("browser.siteControls"); shoot("browser site controls"); leave()
        key("\\", [.command, .shift]); shoot("tab overview"); tap("overview.done")
        key("l", [.command, .option]); shoot("downloads"); leave()
        key("y", .command); shoot("history"); leave()
        key("b", [.command, .option]); shoot("bookmarks"); leave()
        key("t", .command); shoot("start page")
        XCUIDevice.shared.appearance = .dark; shoot("start page dark")
    }
}
