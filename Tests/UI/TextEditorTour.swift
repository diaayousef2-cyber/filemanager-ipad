import XCTest

/// The text editor with Arabic and English, its appearance and its tools, for looking at.
@MainActor final class TextEditorTour: TourCase {
    override var requiresControls: Bool { true }
    private func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    private func press(_ label: String) {
        let button = app.buttons[label].firstMatch
        if button.waitForExistence(timeout: 4), button.isHittable { button.tap(); settle() } else { XCTFail("Missing editor control " + label); dismissPopover() }
    }
    /// Scrolls down to an item of the open folder and opens it.
    private func file(_ name: String) {
        let item = app.descendants(matching: .any)["item." + name].firstMatch
        for _ in 0..<5 where !item.exists { app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.8)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.4))); settle() }
        find("item." + name).tap()
    }
    /// Escape does not reach an open menu: a tap beside it closes it, and does nothing else.
    private func closeMenu() { app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.45)).tap(); settle() }
    private func closePanel() { app.buttons["panel.done"].firstMatch.tap(); settle() }
    func testWriting() {
        start(["--look-ui-fixture"]); app.launch()
        XCTAssertTrue(find("item.Documents").element.waitForExistence(timeout: 60)); wait(4)
        open("Documents"); file("Notes.txt"); wait(1.5); shoot("text")
        let text = app.textViews.firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap(); wait(1)
        text.typeText("\nمرحبًا بالعالم، هذا نصٌّ مُشَكَّلٌ ١٢٣\nEnglish again, then العربية inside it.\nقائمة: File Manager 3.0\n")
        wait(1); shoot("text typing arabic")
        tap("text.look"); wait(1); shoot("text appearance")
        for _ in 0..<4 { tap("text.larger") }
        shoot("text appearance larger"); closePanel(); text.typeText("typed after the change"); shoot("text larger")
        tap("text.tools"); wait(1); shoot("text tools"); closeMenu()
        tap("text.hideKeyboard"); wait(1); shoot("text without keyboard")
        tap("text.look"); wait(1); shoot("text appearance without keyboard"); closePanel()
        tap("text.tools"); shoot("text tools below"); closeMenu()
        tap("text.undo"); shoot("text undone")
        key("f", .command); wait(1.5); shoot("text find")
        let found = app.buttons.allElementsBoundByIndex.first { $0.label == "Done" && $0.identifier != "preview.done" }
        if let found { found.tap(); settle() } else { key(.escape) }
        app.buttons["preview.save"].firstMatch.tap(); wait(1); shoot("text saved")
        app.buttons["preview.done"].firstMatch.tap(); wait(1)
        file("Reading list.md"); wait(1.5); tap("text.preview"); wait(1); shoot("markdown preview")
        app.buttons["preview.done"].firstMatch.tap(); wait(1)
    }
}
