import XCTest

/// Documents as windows, rows dropped onto others and the red of a refused file. Pictures are taken while the finger still holds.
@MainActor final class WindowsTour: TourCase {
    /// The app's own one: there are empty helpers beside it.
    private var window: CGRect { app.windows.allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? app.frame }
    /// Coordinates count from the screen, also when iPadOS shows the app in a smaller window.
    private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        let window = window
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.minX + window.width * x, dy: window.minY + window.height * y))
    }
    private func middle(_ name: String) -> XCUICoordinate { find("item." + name).element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)) }
    private func document(_ name: String) -> XCUIElement { app.descendants(matching: .any)["document." + name].firstMatch }
    private func show() {
        start(["--look-ui-fixture"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Documents"].firstMatch.waitForExistence(timeout: 60)); settle()
        // A run before may have left the app in a smaller window: its three dots grow, and the last of them fills the screen.
        let wide = max(XCUIScreen.main.screenshot().image.size.width, XCUIScreen.main.screenshot().image.size.height)
        guard app.frame.width < wide - 4 else { return }
        print("TOUR window", app.frame, wide)
        let corner = app.coordinate(withNormalizedOffset: .zero)
        corner.withOffset(CGVector(dx: 41, dy: 30)).tap(); settle(); shoot("window buttons")
        corner.withOffset(CGVector(dx: 72, dy: 30)).tap(); settle(); settle(); print("TOUR window now", app.frame)
    }
    private func hold(_ from: XCUICoordinate, _ press: TimeInterval, to: XCUICoordinate, _ name: String, speed: XCUIGestureVelocity = 400, after: TimeInterval = 3) {
        let capture: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shots += 1; picture.name = String(format: "%02d held %@", shots, name); picture.lifetime = .keepAlways; add(picture)
        }
        let timer = Timer(timeInterval: press + after, repeats: false) { _ in MainActor.assumeIsolated { capture() } }
        RunLoop.main.add(timer, forMode: .common)
        from.press(forDuration: press, thenDragTo: to, withVelocity: speed, thenHoldForDuration: 3.5)
        if timer.isValid { print("TOUR no picture while held", name) }
        timer.invalidate(); settle(); shoot(name)
    }

    func testTextClosesByItsPage() {
        show(); open("Documents"); app.swipeUp(); settle(); tap("item.Notes.txt"); settle()
        let notes = document("Notes.txt")
        XCTAssertTrue(notes.waitForExistence(timeout: 8)); shoot("text full screen")
        // Straight down from the page.
        at(0.5, 0.35).press(forDuration: 0.05, thenDragTo: at(0.5, 0.75), withVelocity: 900, thenHoldForDuration: 0); settle()
        XCTAssertFalse(notes.exists, "a text at its top closes by pulling it down"); shoot("text closed")
    }
    func testPDFClosesByItsPage() {
        show(); open("Documents"); open("Invoices"); tap("item.Invoice 2031.pdf"); settle()
        let invoice = document("Invoice 2031.pdf")
        XCTAssertTrue(invoice.waitForExistence(timeout: 8)); shoot("page open")
        at(0.5, 0.4).press(forDuration: 0.05, thenDragTo: at(0.5, 0.85), withVelocity: 900, thenHoldForDuration: 0); settle()
        XCTAssertFalse(invoice.exists, "a page at its top closes by pulling it down"); shoot("page closed")
    }

    func testDropsAndRefusals() {
        show(); open("Documents"); open("Invoices")
        XCTAssertTrue(find("item.Invoice 2031.pdf").element.waitForExistence(timeout: 6))
        hold(middle("Invoice 2031.pdf"), 1, to: at(0.5, 0.05), "file over the top bar")
        XCTAssertTrue(find("item.Invoice 2031.pdf").element.exists)
        hold(middle("Invoice 2031.pdf"), 1, to: middle("Invoice 2032.pdf"), "file onto a file")
        let made = app.descendants(matching: .any)["item.New Folder"].firstMatch
        XCTAssertTrue(made.waitForExistence(timeout: 6))
        // Both in view: the folder and the file under it.
        at(0.8, 0.8).press(forDuration: 0.05, thenDragTo: at(0.8, 0.55), withVelocity: 300, thenHoldForDuration: 0.3); settle()
        hold(middle("Invoice 2033.pdf"), 1, to: made.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), "file onto a folder")
        if app.descendants(matching: .any)["item.New Folder"].firstMatch.exists { open("New Folder") } // staying on it has opened it
        XCTAssertTrue(find("item.Invoice 2033.pdf").element.waitForExistence(timeout: 6)); shoot("in the folder")
    }

    func testRefusedFileIsRed() {
        show(); open("Documents"); open("Invoices")
        XCTAssertTrue(find("item.Invoice 2031.pdf").element.waitForExistence(timeout: 6))
        hold(middle("Invoice 2031.pdf"), 1, to: at(0.5, 0.03), "file over the top bar")
        // Slowly, as a finger comes: iPadOS changes the picture only while it moves.
        hold(middle("Invoice 2031.pdf"), 1, to: at(0.6, 0.04), "file slowly over the top bar", speed: 70, after: 7)
        XCTAssertTrue(find("item.Invoice 2031.pdf").element.exists)
    }
    func testDocumentByItsGrip() {
        show(); open("Documents"); open("Invoices"); tap("item.Invoice 2031.pdf")
        let invoice = document("Invoice 2031.pdf")
        XCTAssertTrue(invoice.waitForExistence(timeout: 8)); settle()
        func grip() -> XCUICoordinate { find("document.grip").element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
        hold(grip(), 0.05, to: at(0.985, 0.5), "document to the right")
        XCTAssertGreaterThan(invoice.frame.maxX, window.maxX - 4); XCTAssertLessThan(invoice.frame.width, app.frame.width * 0.8)
        hold(grip(), 0.05, to: at(0.015, 0.5), "document to the left")
        XCTAssertLessThan(invoice.frame.minX, window.minX + 4)
        hold(grip(), 0.05, to: at(0.5, 0.4), "document afloat")
        XCTAssertTrue(invoice.exists); tap("document.close"); XCTAssertFalse(invoice.exists); shoot("document closed")
    }

    func testFilmsSnapOnBothSides() {
        show(); open("Films")
        for (x, side) in [(0.985, "right"), (0.015, "left")] {
            find("item.Clip 1.mp4").element.pinch(withScale: 2.2, velocity: 2); settle()
            let film = app.descendants(matching: .any)["picture.Clip 1.mp4"].firstMatch
            XCTAssertTrue(film.waitForExistence(timeout: 8))
            hold(film.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), 0.3, to: at(x, 0.5), "film to the " + side)
            if x > 0.5 { XCTAssertGreaterThan(film.frame.maxX, window.maxX - 4) } else { XCTAssertLessThan(film.frame.minX, window.minX + 4) }
            if !app.buttons["picture.close.Clip 1.mp4"].firstMatch.exists { film.tap(); settle() }
            app.buttons["picture.close.Clip 1.mp4"].firstMatch.tap(); settle(); settle()
        }
    }
}
