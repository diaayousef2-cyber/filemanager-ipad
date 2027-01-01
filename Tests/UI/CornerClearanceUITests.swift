import XCTest

/// No button of any screen lies under the browser or the lock button. Opened as a person does, with every animation: the
/// fault this looks for came from how viewers grow out of their tiles. Only made-up files, and a made-up passcode.
@MainActor final class CornerClearanceUITests: TourCase {
    override var requiresControls: Bool { true }
    private static let corners = ["library.lock", "explorer.browser", "browser.files"]
    private static let kinds = ["Note.txt", "Book.pdf", "Page.html", "Pack.zip", "Letter.rtfd.unknown", "Long.log", "Photo.jpg", "Song.wav", "Film.mp4"]

    private func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    private func begin(privately: Bool, options: [String] = []) {
        start(["--look-ui-fixture", "--kinds-ui-fixture"] + options); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 60)); wait(3)
        guard privately else { return }
        for name in ["Projects", "Pictures", "Documents", "Projects"] { open(name); tap("Parent folder") }
        open("Downloads"); wait(1)
        func enter() { for digit in "246813" { app.buttons["passcode.key.\(digit)"].tap() } }
        enter()
        if app.staticTexts["Enter It Again"].waitForExistence(timeout: 5) { enter() }
        XCTAssertTrue(app.buttons["library.lock"].firstMatch.waitForExistence(timeout: 20), "the private library did not open")
        open("Public")
    }
    private func openKinds() {
        open("Projects"); open("Every kind")
        XCTAssertTrue(app.navigationBars["Every kind"].waitForExistence(timeout: 10))
        // A full-width grid groups large video and photo tiles above the documents.
        // Use the compact list so the same fixtures are reachable in both orientations.
        useLayout("List")
    }
    private func useLayout(_ title: String) {
        // Command can stay down in the simulator and turn taps into selection.
        tap("explorer.view")
        app.buttons[title].firstMatch.tap()
        settle()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.9)).tap()
        settle()
    }

    private func visible(_ id: String) -> Step {
        let target = find(id)
        if target.element.exists { return target }
        let list = app.collectionViews["explorer.items"].firstMatch
        if list.exists {
            list.swipeDown(); settle()
            for _ in 0..<3 where !target.element.exists { list.swipeUp(); settle() }
        }
        return target
    }

    private struct DockMeasure {
        let host: CGRect
        let viewport: CGRect
        let clipped: CGRect
        let safe: CGRect

        init?(_ value: Any?) {
            let fields = (value as? String)?.split(separator: ";") ?? []
            func rect(_ field: Substring) -> CGRect? {
                let parts = field.split(separator: ",")
                let n = parts.compactMap { Double(String($0)) }.map { CGFloat($0) }
                guard parts.count == 4, n.count == 4, n.allSatisfy({ $0.isFinite }), n[2] > 0, n[3] > 0 else { return nil }
                return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
            }
            guard fields.count == 6, fields[0] == "dock-clip-v1",
                  let host = rect(fields[1]), let viewport = rect(fields[2]), let clipped = rect(fields[3]), let safe = rect(fields[4]) else { return nil }
            self.host = host; self.viewport = viewport; self.clipped = clipped; self.safe = safe
        }

        // Compare AX and native geometry in the *same* snapshot. Never infer
        // the system-safe region from the navigation bar.
        static func same(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 &&
                abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
        }
        func matches(host: CGRect, list: CGRect) -> Bool {
            Self.same(self.host, host) && Self.same(viewport, list) &&
                self.host.contains(safe) && self.host.contains(clipped) && viewport.contains(clipped)
        }
        func protectedByBar(_ action: CGRect, _ bar: CGRect, contact: CGRect) -> Bool {
            guard bar.minX <= action.minX, action.maxX <= bar.maxX, action.maxY <= bar.maxY,
                  bar.contains(contact), safe.contains(contact), clipped.contains(contact) else { return false }
            // Even if the native list extends all the way to y=0, the entire
            // above-bar portion must be outside the actual system-safe area.
            // A partially exposed row never qualifies, not even by a fraction
            // of a point. No assumption about native clipping or visual fade.
            return action.minY >= bar.minY || safe.minY >= bar.minY
        }
    }
    private struct DockedSong {
        let action: CGRect
        let nav: CGRect
        let measure: DockMeasure
        let browser: CGRect
        let lock: CGRect
        var browserHit: CGRect { action.intersection(browser) }
        var lockHit: CGRect { action.intersection(lock) }
    }

    /// Everything that can be pressed, and the search fields, against the two corners.
    private func clear(_ page: String, coveredExplorer: Bool = false, proveDockedSong: ((DockedSong) -> Void)? = nil,
                       file: StaticString = #filePath, line: UInt = #line) {
        guard let tree = try? app.snapshot() else { XCTFail("no picture of " + page, file: file, line: line); return }
        var buttons: [(node: any XCUIElementSnapshot, media: String?)] = []
        var folderBars: [CGRect] = []
        var lists: [any XCUIElementSnapshot] = []
        var coveredRows: [String] = []
        func collect(_ element: any XCUIElementSnapshot, explorer: Bool = false, cell: (name: String, frame: CGRect)? = nil) {
            let explorer = explorer || element.identifier == "explorer.items"
            var cell = cell
            if proveDockedSong != nil, explorer, element.elementType == .cell, element.identifier.hasPrefix("item.") {
                cell = (String(element.identifier.dropFirst("item.".count)), element.frame)
            }
            if proveDockedSong != nil, element.elementType == .navigationBar, element.identifier == "Every kind", !element.frame.isEmpty { folderBars.append(element.frame) }
            if proveDockedSong != nil, element.elementType == .collectionView, element.identifier == "explorer.items" { lists.append(element) }
            if coveredExplorer, explorer, coveredRows.count < 5, element.identifier.hasPrefix("item.") { coveredRows.append(element.identifier) }
            if [.button, .menuButton, .popUpButton, .searchField, .switch, .slider].contains(element.elementType), element.frame.width > 1, element.frame.height > 1 {
                var media: String?
                // Only the main, full-width action of a real fixture cell with an independently
                // identifiable player. A small accessory or any named control still fails normally.
                if let cell, element.elementType == .button, element.identifier.isEmpty, element.label == cell.name,
                   cell.name == "Song.wav", cell.frame.contains(element.frame),
                   element.frame.width > cell.frame.width * 0.85 { media = cell.name }
                buttons.append((element, media))
            }
            for child in element.children { collect(child, explorer: explorer, cell: cell) }
        }
        collect(tree)
        if coveredExplorer {
            XCTAssertTrue(coveredRows.isEmpty, page + ": covered file rows are still exposed: " + coveredRows.prefix(5).joined(separator: ", "), file: file, line: line)
        }
        if page == "Song.wav" || page == "Film.mp4" {
            // Prove the same snapshot being checked actually includes paused media chrome.
            XCTAssertTrue(buttons.contains { $0.node.identifier == "player.close" }, page + ": measured without Close")
            XCTAssertTrue(buttons.contains { $0.node.identifier == "player.play" && $0.node.label == "Play" }, page + ": measured without a paused transport")
        }
        let places = buttons.map { $0.node }.filter { Self.corners.contains($0.identifier) }
        XCTAssertFalse(places.isEmpty, page + ": no corner button at all", file: file, line: line)
        // One narrowly qualified synthetic row, and only the left-docked
        // folder. Both real corner contacts must exist in this snapshot and
        // both will subsequently be exercised; no per-button waiver.
        var song: DockedSong?
        if proveDockedSong != nil, page == "folder, Dock Left", !coveredExplorer,
           folderBars.count == 1, let bar = folderBars.first, lists.count == 1, let list = lists.first,
           let measure = DockMeasure(list.value), measure.matches(host: tree.frame, list: list.frame) {
            let candidates = buttons.filter { $0.media == "Song.wav" && $0.node.isEnabled }
            let browser = places.filter { $0.identifier == "explorer.browser" && $0.isEnabled }
            let lock = places.filter { $0.identifier == "library.lock" && $0.isEnabled }
            if candidates.count == 1, browser.count == 1, lock.count == 1 {
                let candidate = DockedSong(action: candidates[0].node.frame, nav: bar, measure: measure,
                                           browser: browser[0].frame, lock: lock[0].frame)
                let both = [candidate.browserHit, candidate.lockHit]
                if both.allSatisfy({ !$0.isNull && $0.width > 3 && $0.height > 3 &&
                    measure.protectedByBar(candidate.action, bar, contact: $0) }) {
                    song = candidate
                }
            }
        }
        for corner in places {
            for (button, media) in buttons where !Self.corners.contains(button.identifier) {
                let shared = button.frame.intersection(corner.frame)
                // The glass of two neighbours may touch.
                guard !shared.isNull, shared.width > 3, shared.height > 3 else { continue }
                if let song, media == "Song.wav", button.frame == song.action,
                   (corner.identifier == "explorer.browser" && corner.frame == song.browser ||
                    corner.identifier == "library.lock" && corner.frame == song.lock) {
                    continue
                }
                XCTFail("\(page): “\(button.identifier.isEmpty ? button.label : button.identifier)” \(button.frame) lies under \(corner.identifier) \(corner.frame)", file: file, line: line)
                shoot("under a corner, " + page)
            }
        }
        if let song {
            print("Dock clearance witness: Song \(song.action); nav \(song.nav); actual safe \(song.measure.safe); Browser \(song.browserHit); Lock \(song.lockHit)")
            proveDockedSong?(song)
        }
    }
    /// Done does what it says and does not lock.
    private func closeViewer(_ page: String, privately: Bool) {
        let done = app.buttons["preview.done"].firstMatch
        if done.exists {
            XCTAssertFalse(done.frame.isEmpty, page + ": Done has no tap target")
            done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            let canvas = playerCanvas(page), close = visiblePlayerClose(page)
            close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(canvas.waitForNonExistence(timeout: 8), page + ": the actual player did not close")
        }
        wait(1)
        if privately { XCTAssertTrue(app.buttons["library.lock"].firstMatch.exists, page + ": Done locked the library") }
        XCTAssertTrue(app.navigationBars["Every kind"].waitForExistence(timeout: 8), page + " did not close")
        XCTAssertTrue(done.waitForNonExistence(timeout: 6), page + " viewer stayed open")
    }
    private func playerCanvas(_ page: String) -> XCUIElement {
        app.descendants(matching: .any)["player.canvas." + page].firstMatch
    }
    private func visiblePlayerClose(_ page: String) -> XCUIElement {
        let canvas = playerCanvas(page), close = app.buttons["player.close"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 8), page + ": the actual player opened")
        if !close.exists { canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 6), page + ": a tap must reveal the player's close button")
        return close
    }
    private func exercisePhotoChrome(_ page: String) {
        let canvas = playerCanvas(page), close = visiblePlayerClose(page)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 6), "the photo's controls hide on a deliberate tap")
        XCTAssertTrue(canvas.exists, "hiding controls did not close the photo")
        shoot("photo controls hidden")
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        XCTAssertTrue(close.waitForExistence(timeout: 6), "a second real tap reveals the controls")
    }
    /// The walk measures *visible* controls. Audio also auto-hides its toolbar
    /// while playing, and the six-second tone can end before the second AX
    /// snapshot. Repeat One is scoped to these walks; pause the actual media
    /// through its real transport before measuring and closing.
    private func pauseForClearance(_ name: String, centerGesture: Bool = false) {
        let canvas = playerCanvas(name), canvasID = "player.canvas." + name
        // Read app snapshots, not a missing play element that XCTest
        // retries for several seconds while the normal three-second chrome timer
        // keeps running. Only a real, visible, enabled native control may be tapped.
        func visible(_ node: any XCUIElementSnapshot, _ id: String) -> (any XCUIElementSnapshot)? {
            if node.identifier == id, !node.frame.isEmpty { return node }
            for child in node.children {
                if let found = visible(child, id) { return found }
            }
            return nil
        }
        func record(_ tree: (any XCUIElementSnapshot)?, _ title: String, image: XCUIScreenshot) {
            let screen = XCTAttachment(screenshot: image)
            screen.name = name + " " + title + " screen"; screen.lifetime = .keepAlways; add(screen)
            var rows: [String] = []
            func collect(_ node: any XCUIElementSnapshot, depth: Int = 0) {
                rows.append(String(repeating: " ", count: depth) +
                            "\(node.elementType) \(node.identifier) \(node.label) \(node.frame) enabled=\(node.isEnabled)")
                for child in node.children { collect(child, depth: depth + 1) }
            }
            if let tree { collect(tree) }
            let hierarchy = XCTAttachment(string: rows.isEmpty ? "No current app snapshot" : rows.joined(separator: "\n"))
            hierarchy.name = name + " " + title + " hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        }

        let viewport: CGRect, beforeImage: XCUIScreenshot
        var before: (any XCUIElementSnapshot)? = nil
        if centerGesture {
            // The actual video showed Pause at 0:02 while the old code was taking
            // a screenshot; the following AX query then saw already-hidden bars.
            // Observe the playing transport first, with no initial screenshot or
            // delayed element wait. Never use the invisible keyboard shortcuts.
            func samplePlaying(for seconds: TimeInterval) -> Bool {
                let until = ProcessInfo.processInfo.systemUptime + seconds
                repeat {
                    if let tree = try? app.snapshot() {
                        before = tree
                        if let film = visible(tree, canvasID), tree.frame.contains(film.frame),
                           let p = visible(tree, "player.play"), p.elementType == .button,
                           p.isEnabled, p.label == "Pause", film.frame.contains(p.frame) { return true }
                    }
                    wait(0.12)
                } while ProcessInfo.processInfo.systemUptime < until
                return false
            }
            if !samplePlaying(for: 8), let tree = before, let film = visible(tree, canvasID),
               tree.frame.contains(film.frame), visible(tree, "player.play") == nil {
                // A single genuine reveal, only on this rendered film with hidden bars.
                // Some recognizers wait to exclude a double tap. Poll the resulting
                // tree; never repeat the touch to force a desired state.
                app.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: film.frame.midX - tree.frame.minX,
                                         dy: film.frame.minY + film.frame.height * 0.4 - tree.frame.minY)).tap()
                _ = samplePlaying(for: 5)
            }
            viewport = before?.frame ?? .zero
            beforeImage = XCUIScreen.main.screenshot()
        } else {
            guard canvas.waitForExistence(timeout: 8) else { return XCTFail(name + ": the actual player did not open") }
            viewport = app.frame
            guard let initial = try? app.snapshot(), visible(initial, canvasID) != nil else {
                record(nil, "missing player", image: XCUIScreen.main.screenshot())
                return XCTFail(name + ": the actual player is not rendered")
            }
            // For an actual button tap the current hit witness must follow the screenshot.
            beforeImage = XCUIScreen.main.screenshot()
            before = try? app.snapshot()
            if let current = before, visible(current, canvasID) != nil,
               visible(current, "player.play") == nil {
                canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
                before = try? app.snapshot()
            }
        }
        if !centerGesture { record(before, "pre-pause scene and latest tree", image: beforeImage) }
        guard let before, visible(before, canvasID) != nil,
              let play = visible(before, "player.play"), play.label == "Pause", play.isEnabled,
              !viewport.isEmpty, viewport.insetBy(dx: -3, dy: -3).contains(play.frame) else {
            if centerGesture { record(before, "pre-pause scene and latest tree", image: beforeImage) }
            return XCTFail(name + ": no current visible enabled Pause control")
        }
        if centerGesture {
            // For the dock geometry setup only, witness that the film is
            // playing and use the normal center double-tap gesture. Unlike
            // the disappearing transport button, this gesture works with
            // either visible or hidden chrome.
            guard play.elementType == .button, let surface = visible(before, canvasID),
                  viewport.contains(surface.frame), surface.frame.contains(play.frame) else {
                return XCTFail("Expected the real playing film and visible Pause witness")
            }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: surface.frame.midX - viewport.minX,
                                     dy: surface.frame.minY + surface.frame.height * 0.42 - viewport.minY)).doubleTap()
            record(before, "pre-pause scene and latest tree", image: beforeImage)
        } else {
            app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "player.play", "Pause")).firstMatch.tap()
        }

        // Poll the observed resulting tree only; never re-send the input to hide
        // a failed touch. Both visible Play and Close must persist on this canvas.
        var after: (any XCUIElementSnapshot)?
        var paused = false
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let tree = try? app.snapshot() {
                after = tree
                if visible(tree, canvasID) != nil,
                   let play = visible(tree, "player.play"), play.label == "Play", play.isEnabled,
                   visible(tree, "player.close") != nil {
                    paused = true
                    break
                }
            }
            wait(0.25)
        } while Date() < deadline
        record(after, "pause result", image: XCUIScreen.main.screenshot())
        guard paused else {
            return XCTFail(name + (centerGesture ? ": the real center double tap did not pause with visible controls" :
                                   ": the real Play/Pause button did not leave a paused player with visible controls"))
        }
        if centerGesture {
            guard let after, let clock = visible(after, "player.timeline")?.value as? String, !clock.isEmpty else {
                return XCTFail(name + ": the paused film did not report a current playback time")
            }
            wait(1.2)
            guard let settled = try? app.snapshot(), visible(settled, canvasID) != nil,
                  let play = visible(settled, "player.play"), play.label == "Play", play.isEnabled,
                  let current = visible(settled, "player.timeline")?.value as? String else {
                return XCTFail(name + ": the actual player did not remain paused")
            }
            XCTAssertEqual(current, clock, name + ": the paused film's playback time continued moving")
        }
    }
    private func viewers(privately: Bool) {
        for kind in Self.kinds {
            visible("item." + kind).tap()
            if kind == "Song.wav" || kind == "Film.mp4" {
                // Pause as soon as the actual media canvas opens, before the
                // normal auto-hide. Other viewers still settle as before.
                pauseForClearance(kind)
            } else {
                wait(1.6)
                if kind == "Photo.jpg" { exercisePhotoChrome(kind) }
            }
            clear(kind, coveredExplorer: true)
            closeViewer(kind, privately: privately)
        }
    }

    func testPrivateViewers() { begin(privately: true, options: ["--still-ui", "-defaultRepeat", "one"]); openKinds(); clear("folder"); viewers(privately: true) }
    func testPublicViewers() { begin(privately: false, options: ["--still-ui", "-defaultRepeat", "one"]); openKinds(); clear("folder"); viewers(privately: false) }
    func testPrivateViewersUprightAndTurned() {
        begin(privately: true); openKinds()
        for kind in ["Note.txt", "Pack.zip", "Book.pdf"] {
            XCUIDevice.shared.orientation = .landscapeLeft; wait(1.5)
            visible("item." + kind).tap(); wait(1.6)
            XCUIDevice.shared.orientation = .portrait; wait(2); clear(kind + " turned upright", coveredExplorer: true)
            XCUIDevice.shared.orientation = .landscapeLeft; wait(2); clear(kind + " turned back", coveredExplorer: true)
            closeViewer(kind, privately: true)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
    }
    private func point(_ absolute: CGPoint) -> XCUICoordinate {
        let window = app.frame
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: absolute.x - window.minX, dy: absolute.y - window.minY))
    }

    /// Prove a row that had scrolled behind the glass can actually be reached, tapped and
    /// opened. Tapping by screen coordinate, unlike element.tap(), cannot quietly scroll it for us.
    private func openScrolledMedia(_ name: String) {
        let list = app.collectionViews["explorer.items"].firstMatch, bar = app.navigationBars["Every kind"].firstMatch
        let row = list.cells["item." + name].firstMatch, lock = app.buttons["library.lock"].firstMatch
        let browser = app.buttons["explorer.browser"].firstMatch
        guard list.exists, bar.exists, lock.exists, browser.exists else { return XCTFail("Missing the actual docked folder, bar or corner") }
        for attempt in 0...3 {
            let viewport = list.frame.intersection(app.frame), top = max(viewport.minY, bar.frame.maxY)
            guard viewport.width > 44, viewport.maxY - top > 88 else { return XCTFail("Missing readable file viewport") }
            let readable = CGRect(x: viewport.minX, y: top, width: viewport.width, height: viewport.maxY - top)
            let frame = row.exists ? row.frame : .null
            if !frame.isNull, !frame.isEmpty, readable.contains(frame), row.isEnabled,
               !frame.intersects(lock.frame), !frame.intersects(browser.frame) {
                shoot("Reachable after scrolling, " + name)
                point(CGPoint(x: frame.midX, y: frame.midY)).tap()
                guard playerCanvas(name).waitForExistence(timeout: 10) else { return XCTFail("The visible row did not open " + name) }
                closeViewer(name, privately: true)
                return
            }
            guard attempt < 3 else { break }
            // The witnessed row was above the readable area. If a drag carries it past the
            // other edge, drag back. Never gesture on a toolbar, a divider, or the movie.
            let dy = readable.height * ((!frame.isNull && frame.midY > readable.midY) ? -0.28 : 0.28)
            point(CGPoint(x: readable.midX, y: readable.midY - dy / 2)).press(forDuration: 0.07,
                thenDragTo: point(CGPoint(x: readable.midX, y: readable.midY + dy / 2)), withVelocity: .slow, thenHoldForDuration: 0.15)
            settle()
        }
        XCTFail("A row under the folder bar could not be brought fully clear: " + name)
    }

    // This independent diagnostic can investigate an upper strip even when
    // it is exposed inside the safe area; the acceptance test cannot.
    func testDockLeftScrolledSongRealTouchOwnership() {
        walkDockedFilm(inspectTopStrip: true)
    }

    private func inspectDockLeftSong(picture: XCUIElement, divider: XCUIElement,
                                     strictWitness: DockedSong? = nil, beforeLock: (() -> Void)? = nil) {
        let name = "Song.wav", list = app.collectionViews["explorer.items"].firstMatch
        let row = list.cells["item." + name].firstMatch
        let action = row.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "", name))
        let nav = app.navigationBars["Every kind"].firstMatch, browser = app.buttons["explorer.browser"].firstMatch
        let files = app.buttons["browser.files"].firstMatch, lock = app.buttons["library.lock"].firstMatch
        let song = playerCanvas(name)
        func evidence(_ description: String) {
            print("DOCK-TOUCH: " + description)
            let note = XCTAttachment(string: description); note.name = "Dock touch observations"; note.lifetime = .keepAlways; add(note)
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); image.name = "Dock touch scene"; image.lifetime = .keepAlways; add(image)
        }
        func sameRect(_ a: CGRect, _ b: CGRect) -> Bool {
            DockMeasure.same(a, b)
        }
        func observation(_ fields: [Substring]) -> (seq: Int, point: CGPoint, owner: String)? {
            guard fields.count == 6 else { return nil }
            let values = fields[5].split(separator: ",", maxSplits: 3)
            guard values.count == 4, let seq = Int(values[0]), let x = Double(values[1]), let y = Double(values[2]), x.isFinite, y.isFinite else { return nil }
            return (seq, CGPoint(x: CGFloat(x), y: CGFloat(y)), String(values[3]))
        }
        func inFolder() -> Bool { nav.exists && list.exists && browser.exists && lock.exists && picture.exists && divider.exists && !song.exists }
        func goBackFromBrowser() -> Bool {
            guard files.waitForExistence(timeout: 8), files.isEnabled, app.buttons["browser.newTab"].firstMatch.waitForExistence(timeout: 6),
                  !song.exists else { return false }
            let f = files.frame
            guard !f.isEmpty else { return false }
            point(CGPoint(x: f.midX, y: f.midY)).tap()
            return nav.waitForExistence(timeout: 10) && inFolder()
        }
        guard inFolder(), list.isEnabled, row.exists, action.count == 1, action.firstMatch.isEnabled else {
            return XCTFail("The actual docked folder and unique primary Song.wav action must be present")
        }
        let label = list.value as? String
        let fields = label?.split(separator: ";") ?? []
        guard let before = observation(fields), let measure = DockMeasure(label),
              measure.matches(host: app.frame, list: list.frame) else {
            return XCTFail("Missing or mismatched host/collection measurements in screen coordinates: \(label ?? "nil"); app \(app.frame); AX list \(list.frame)")
        }
        let host = measure.host, native = measure.viewport, clipped = measure.clipped, safe = measure.safe
        let a = action.firstMatch.frame, b = nav.frame, br = browser.frame, lk = lock.frame
        let browserHit = a.intersection(br), lockHit = a.intersection(lk)
        guard row.frame.insetBy(dx: -0.5, dy: -0.5).contains(a), a.width > row.frame.width * 0.85,
              strictWitness != nil || a.minY < b.minY, a.maxY <= b.maxY, b.minX <= a.minX, a.maxX <= b.maxX,
              browserHit.width > 3, browserHit.height > 3, lockHit.width > 3, lockHit.height > 3,
              b.contains(browserHit), b.contains(lockHit) else {
            evidence("Observed action \(a); nav \(b); Browser \(br); Lock \(lk); clip \(clipped); safe \(safe)")
            return XCTFail("The specific above-bar sliver and both corner contacts were not reproduced; no clipping conclusion")
        }
        if let witness = strictWitness {
            guard witness.action == a, witness.nav == b, witness.browser == br, witness.lock == lk,
                  witness.measure.host == host, witness.measure.viewport == native, witness.measure.clipped == clipped,
                  witness.measure.safe == safe,
                  measure.protectedByBar(a, b, contact: browserHit), measure.protectedByBar(a, b, contact: lockHit) else {
                return XCTFail("The exact same-snapshot clipped/safe-area and corner witness changed before the actual touch")
            }
        }
        let above = CGRect(x: a.minX, y: a.minY, width: a.width, height: max(0, b.minY - a.minY))
        let visible = above.intersection(clipped), eligible = visible.intersection(safe)
        evidence("Song action \(a); nav \(b); Browser overlap \(browserHit); Lock overlap \(lockHit); host \(host); native collection \(native); clipped viewport \(clipped); system-safe area \(safe); above bar \(above); within clip \(visible); within clip AND safe \(eligible)")
        var unresolved: String?
        if !eligible.isNull && !eligible.isEmpty {
            guard strictWitness == nil else { return XCTFail("An actionable above-bar strip remains within the actual system-safe area: \(eligible)") }
            guard eligible.width >= 1, eligible.height >= 1 else { return XCTFail("An in-app sliver remained too small for an unambiguous physical contact: \(eligible)") }
            let top = CGPoint(x: eligible.midX, y: eligible.midY)
            guard a.contains(top), above.contains(top), clipped.contains(top), safe.contains(top), !b.contains(top), !br.contains(top), !lk.contains(top),
                  sameRect(action.firstMatch.frame, a), sameRect(nav.frame, b) else { return XCTFail("The top contact moved or is not in the measurable strip") }
            point(top).tap()
            if song.waitForExistence(timeout: 4) {
                let result = "Physical touch \(top) opened the actual Song.wav above the nav bar: this row is not wholly clipped."
                unresolved = result; evidence(result); closeViewer(name, privately: true)
            } else if files.exists {
                let result = "Physical touch \(top) opened Browser outside its measured frame."
                unresolved = result; evidence(result); guard goBackFromBrowser() else { return XCTFail("Could not restore the real folder after that top contact") }
            } else {
                let latest = list.exists ? (list.value as? String)?.split(separator: ";") ?? [] : []
                let received = observation(latest)
                if let received, received.seq == before.seq + 1, hypot(received.point.x - top.x, received.point.y - top.y) <= 2,
                   (received.owner == "navigation" || received.owner.hasPrefix("host.")), inFolder() {
                    evidence("The actual contact at \(received.point) went to \(received.owner), not the collection or a media cell. The folder remained visible. This establishes the sampled touch, not clipping of the entire strip.")
                } else {
                    let result = "Physical touch \(top) did not open Song.wav or establish a non-row recipient. Native observation: \(latest.last.map(String.init) ?? "missing"). No clipping conclusion."
                    unresolved = result; evidence(result)
                }
            }
        } else {
            evidence(visible.isNull || visible.isEmpty
                     ? "The measured strip is outside the native clipped viewport; no row tap there."
                     : "The strip intersects the native collection only outside the host's system-safe area; no system-area tap and no claim that the native view clips it.")
        }
        guard inFolder(), action.count == 1, sameRect(action.firstMatch.frame, a), sameRect(browser.frame, br),
              browser.isEnabled else { return XCTFail("The original folder or measured Browser/row contact moved before its physical test") }
        let contact = CGPoint(x: browserHit.midX, y: browserHit.midY)
        point(contact).tap()
        guard goBackFromBrowser() else { return XCTFail("The physical Browser/row overlap did not open real Browser and return to the docked folder") }
        evidence("Physical contact \(contact) opened Browser; Files restored the same docked folder.")

        // Force a real scroll even if switching screens restored a different
        // offset. Only the collection's unobstructed middle receives the drag.
        guard row.exists else { return XCTFail("Song was not present after returning from Browser") }
        let readable = clipped.intersection(safe).intersection(CGRect(x: native.minX, y: b.maxY, width: native.width, height: max(0, native.maxY - b.maxY)))
        guard !readable.isNull, readable.height > 180 else { return XCTFail("No clear interactive viewport for scrolling") }
        let rowBefore = row.frame.midY, distance = min(150, readable.height * 0.22) * (rowBefore < readable.midY ? 1 : -1)
        point(CGPoint(x: readable.midX, y: readable.midY - distance / 2)).press(forDuration: 0.06,
            thenDragTo: point(CGPoint(x: readable.midX, y: readable.midY + distance / 2)), withVelocity: .slow, thenHoldForDuration: 0.2)
        settle()
        guard row.exists, abs(row.frame.midY - rowBefore) >= 8 else { return XCTFail("The real collection drag did not move Song.wav") }
        openScrolledMedia(name)
        beforeLock?()
        guard inFolder(), lock.isEnabled, sameRect(lock.frame, lk) else { return XCTFail("The actual docked folder and lock did not return after opening Song.wav") }
        let lockPoint = CGPoint(x: lockHit.midX, y: lockHit.midY)
        guard lock.frame.contains(lockPoint) else { return XCTFail("The real lock moved away from its measured contact") }
        point(lockPoint).tap()
        guard lock.waitForNonExistence(timeout: 10), app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10),
              !nav.exists else { return XCTFail("The physical lock contact did not close this private folder and return to public Files") }
        evidence("Scrolled Song.wav with a physical drag, opened and closed it at its clear location, then independently locked using \(lockPoint).")
        if let unresolved { XCTFail(unresolved) }
    }

    /// A film docked at the side the lock stands at, and at the other one.
    func testPrivateViewersBesideADockedFilm() { walkDockedFilm(inspectTopStrip: false) }

    private func walkDockedFilm(inspectTopStrip: Bool) {
        // Song.wav is a six-second fixture. Keep it playing until the real Close tap;
        // otherwise a slow accessibility round trip can race its ordinary end-of-queue close.
        // As in the other viewer walks, launch with the supported Repeat One preference.
        begin(privately: true, options: ["--still-ui", "--measure-docked-explorer-clip", "-defaultRepeat", "one"]); openKinds()
        // The two-minute synthetic film is playing as soon as it opens. Use the
        // existing center double-tap pause for this dock geometry setup; other
        // tests independently exercise the visible transport button.
        visible("item.Film.mp4").tap()
        pauseForClearance("Film.mp4", centerGesture: true)
        let full = playerCanvas("Film.mp4")
        let picture = app.descendants(matching: .any)["picture.canvas.Film.mp4"].firstMatch
        XCTAssertTrue(full.exists)
        tap("player.picture")
        XCTAssertTrue(picture.waitForExistence(timeout: 12), "The actual Film picture did not open")
        XCTAssertTrue(full.waitForNonExistence(timeout: 10), "The Film was not reduced to a picture")
        for (side, right) in [("Dock Right", true), ("Dock Left", false)] {
            let more = app.buttons["picture.more.Film.mp4"].firstMatch
            if !more.exists { picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap(); settle() }
            guard more.waitForExistence(timeout: 5) else { XCTFail("Missing picture menu"); return }
            more.tap(); settle()
            let dock = app.buttons[side].firstMatch
            guard dock.waitForExistence(timeout: 4), dock.isEnabled else { return XCTFail("Missing or disabled dock action " + side) }
            dock.tap()
            wait(1.5)
            let divider = app.descendants(matching: .any)["dock.divider." + (right ? "trailing" : "leading")].firstMatch
            let opposite = app.descendants(matching: .any)["dock.divider." + (right ? "leading" : "trailing")].firstMatch
            XCTAssertTrue(divider.waitForExistence(timeout: 10), "The chosen dock never appeared: " + side)
            XCTAssertTrue(opposite.waitForNonExistence(timeout: 10), "The old dock stayed open: " + side)
            XCTAssertTrue(picture.exists)
            let frame = picture.frame, viewport = app.frame, edge = divider.frame
            XCTAssertFalse(frame.isEmpty || edge.isEmpty, side + ": missing real picture or divider geometry")
            XCTAssertTrue(viewport.insetBy(dx: -3, dy: -3).contains(frame), side + ": picture is outside the window")
            if right {
                XCTAssertEqual(frame.maxX, viewport.maxX, accuracy: 3, "The right dock is not at the right window edge")
                XCTAssertEqual(edge.midX, frame.minX, accuracy: 4, "The right divider does not meet the picture")
            } else {
                XCTAssertEqual(frame.minX, viewport.minX, accuracy: 3, "The left dock is not at the left window edge")
                XCTAssertEqual(edge.midX, frame.maxX, accuracy: 4, "The left divider does not meet the picture")
            }
            shoot("Actual Film and divider, " + side)
            func exerciseViewers() {
                for kind in ["Note.txt", "Pack.zip"] {
                    visible("item." + kind).tap(); wait(1.6)
                    clear(kind + ", " + side, coveredExplorer: true)
                    closeViewer(kind, privately: true)
                    XCTAssertTrue(picture.exists && divider.exists, kind + ": the Film did not stay in " + side)
                }
            }
            if right {
                clear("folder, " + side)
            } else if inspectTopStrip {
                inspectDockLeftSong(picture: picture, divider: divider)
                return
            } else {
                var witness: DockedSong?
                clear("folder, " + side, proveDockedSong: { observed in
                    XCTAssertNil(witness, "More than one unique witnessed row")
                    witness = observed
                })
                if let witness {
                    inspectDockLeftSong(picture: picture, divider: divider, strictWitness: witness, beforeLock: exerciseViewers)
                    return
                }
                // No exception was needed: still exercise the foreground
                // Browser in the same folder as an ordinary button.
                let browser = app.buttons["explorer.browser"].firstMatch, files = app.buttons["browser.files"].firstMatch
                guard browser.exists, browser.isEnabled, !browser.frame.isEmpty else { return XCTFail("Missing the docked Browser") }
                let f = browser.frame
                point(CGPoint(x: f.midX, y: f.midY)).tap()
                guard files.waitForExistence(timeout: 8), files.isEnabled,
                      app.buttons["browser.newTab"].firstMatch.waitForExistence(timeout: 6) else { return XCTFail("Docked Browser did not open") }
                let back = files.frame
                point(CGPoint(x: back.midX, y: back.midY)).tap()
                guard app.navigationBars["Every kind"].waitForExistence(timeout: 10),
                      picture.exists, divider.exists, browser.exists else { return XCTFail("Files did not return to the same docked folder") }
            }
            exerciseViewers()
        }
        let lock = app.buttons["library.lock"].firstMatch
        let leftDivider = app.descendants(matching: .any)["dock.divider.leading"].firstMatch
        guard app.navigationBars["Every kind"].firstMatch.exists, picture.exists, leftDivider.exists,
              lock.exists, !lock.frame.isEmpty else { return XCTFail("Missing the original docked folder, film, divider or lock") }
        let target = CGPoint(x: lock.frame.midX, y: lock.frame.midY)
        guard lock.frame.contains(target) else { return XCTFail("The measured lock contact is no longer inside the lock") }
        point(target).tap()
        XCTAssertTrue(lock.waitForNonExistence(timeout: 10), "The lock contact did not close the private library")
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10), "Lock did not return to public Files")
    }
    func testPrivateScreensAndPanels() {
        begin(privately: true); openKinds()
        tap("explorer.select"); clear("select mode"); tap("explorer.done")
        tap("explorer.view"); clear("view options"); dismissPopover()
        tap("playlists.open"); clear("albums"); tap("Parent folder")
        tap("place.settings"); clear("settings")
        for page in ["appearance", "files", "playback", "downloads", "storage", "security", "backup"] {
            tap("settings." + page); wait(0.6); clear("settings, " + page); tap("page.back")
        }
        tap("page.back")
        tap("explorer.browser"); wait(1.5); clear("browser")
        // UIKit can expose menu actions by their visible title alone.
        for title in ["Bookmarks", "Reading List", "Browser Settings"] {
            tap("browser.actions")
            let choice = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 6), title)
            choice.tap(); wait(0.8); clear(title); leave()
        }
        key("\\", [.command, .shift]); wait(1); clear("tab overview")
        tap("overview.done"); tap("browser.files"); wait(1)
        // Beside each other.
        key("3", [.command, .option]); wait(1.5); clear("side by side")
    }
    /// A separate touch path; it must not stand in for the Command-Shift-backslash check above.
    func testPrivateBrowserOverviewOpensFromVisibleNewTabHoldAndDoneReturnsToSameTab() {
        begin(privately: true)
        tap("explorer.browser")
        let tabs = app.buttons.matching(identifier: "browser.tab")
        XCTAssertTrue(tabs.firstMatch.waitForExistence(timeout: 12))
        let selected = tabs.allElementsBoundByIndex.filter { $0.isSelected }
        guard selected.count == 1, let current = selected.first else { XCTFail("Expected one active browser tab"); return }
        let originalTitle = current.label, originalCount = tabs.count
        XCTAssertFalse(originalTitle.isEmpty); XCTAssertGreaterThan(originalCount, 0)

        // A 72pt floating corner can be the key window. Use the real control's
        // center in app coordinates and prove both screen transitions independently.
        func center(_ button: XCUIElement) -> XCUICoordinate {
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            let frame = button.frame, screen = app.frame
            XCTAssertTrue(button.isEnabled && screen.contains(frame))
            XCTAssertGreaterThanOrEqual(frame.width, 43.5); XCTAssertGreaterThanOrEqual(frame.height, 43.5)
            return app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: frame.midX - screen.minX, dy: frame.midY - screen.minY))
        }
        let overview = app.descendants(matching: .any)["browser.overview"].firstMatch
        XCTAssertFalse(overview.exists)
        center(app.buttons["browser.newTab"].firstMatch).press(forDuration: 0.8)
        XCTAssertTrue(overview.waitForExistence(timeout: 12), "The physical hold must open the overview")
        let cards = app.buttons.matching(identifier: "overview.card")
        XCTAssertTrue(cards.matching(NSPredicate(format: "label == %@", originalTitle)).firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(cards.count, originalCount, "Holding New Tab must not add a tab")
        clear("private overview opened by touch")
        shoot("private overview before actual Done")
        center(app.buttons["overview.done"].firstMatch).tap()
        XCTAssertTrue(overview.waitForNonExistence(timeout: 12))
        XCTAssertTrue(tabs.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(tabs.allElementsBoundByIndex.filter { $0.isSelected }.map { $0.label }, [originalTitle])
        XCTAssertEqual(tabs.count, originalCount)
        tap("browser.files")
        XCTAssertTrue(app.buttons["library.lock"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["item.Projects"].firstMatch.waitForExistence(timeout: 10))
    }
    /// The bars at the lower end of pages stand whole above the edge of the screen.
    func testBottomBarsStandAboveTheEdge() {
        begin(privately: false); openKinds()
        let bottom = app.windows.allElementsBoundByIndex.map(\.frame.maxY).max() ?? 0
        func whole(_ id: String, _ page: String) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8), page)
            XCTAssertLessThanOrEqual(button.frame.maxY, bottom - 8, page + " is cut off by the lower edge"); shoot(page)
        }
        visible("item.Note.txt").tap(); wait(1.5); whole("text.look", "text bar")
        let text = app.textViews["editor.text"].firstMatch
        text.tap(); wait(1); tap("text.hideKeyboard"); wait(1); whole("text.look", "text bar after typing"); closeViewer("Note.txt", privately: false)
        visible("item.Book.pdf").tap(); wait(1.5); whole("pdf.page", "pages of a PDF"); closeViewer("Book.pdf", privately: false)
        visible("item.Long.log").tap(); wait(2.5); whole("pdf.page", "parts of a long text"); closeViewer("Long.log", privately: false)
        tap("explorer.select"); visible("item.Note.txt").tap(); wait(0.6); whole("Share", "selection bar"); tap("explorer.done")
    }

    // MARK: Open With

    private func chooseOpenWith(_ kind: String) {
        let menu = app.buttons["Open With"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 6)); menu.tap(); settle()
        let choice = app.buttons[kind].firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 6), kind); choice.tap(); wait(1.8)
    }

    /// Only the endless decoration is stilled; finite menu/sheet/player
    /// transitions and the actual Open With actions still run.
    func testOpenWithPDFRestoresAfterWrongKindAndKeepsChoice() {
        begin(privately: true, options: ["--still-ui"]); openKinds()
        visible("item.Scan.dat").press(forDuration: 1.1); chooseOpenWith("PDF")
        XCTAssertTrue(app.buttons["pdf.page"].firstMatch.waitForExistence(timeout: 8), "a PDF without its name"); shoot("open with pdf")
        tap("preview.more"); chooseOpenWith("Video")
        XCTAssertTrue(app.staticTexts["This Cannot Be Played"].firstMatch.waitForExistence(timeout: 15)); clear("cannot be played", coveredExplorer: true); shoot("open with wrong")
        chooseOpenWith("PDF"); XCTAssertTrue(app.buttons["pdf.page"].firstMatch.waitForExistence(timeout: 8), "from where it failed")
        tap("preview.more"); app.buttons["Open With"].firstMatch.tap(); settle(); app.buttons["Always Open This Way"].firstMatch.tap(); wait(1.5)
        closeViewer("Scan.dat", privately: true)
        visible("item.Scan.dat").tap(); XCTAssertTrue(app.buttons["pdf.page"].firstMatch.waitForExistence(timeout: 8), "it stays a PDF")
        closeViewer("Scan.dat", privately: true)
    }

    /// Independent file/phase: do not spend its time allowance on the preceding PDF walk.
    func testOpenWithHTMLAsTextThenInvalidPicture() {
        begin(privately: true, options: ["--still-ui"]); openKinds()
        let editor = app.textViews["editor.text"].firstMatch
        func verifySource(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(editor.waitForExistence(timeout: 8), file: file, line: line)
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "<h1>Hello</h1><p>A page.</p>"), object: editor)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 8), .completed, "The editor must contain the original Page.html source", file: file, line: line)
        }
        // Exercise the Explorer context menu once, then the real viewer and error-screen menus.
        visible("item.Page.html").press(forDuration: 1.1); chooseOpenWith("Text")
        verifySource(); shoot("source of a page")
        tap("preview.more"); chooseOpenWith("Picture")
        let notPicture = app.staticTexts["Cannot Show This File"].firstMatch
        XCTAssertTrue(notPicture.waitForExistence(timeout: 8)); XCTAssertTrue(editor.waitForNonExistence(timeout: 8)); shoot("no picture")
        chooseOpenWith("Text"); verifySource()
        XCTAssertTrue(notPicture.waitForNonExistence(timeout: 8)); closeViewer("Page.html", privately: true)
        XCTAssertTrue(visible("item.Page.html").element.waitForExistence(timeout: 8))
    }

    // MARK: Swiping over files

    func testSwipesChooseAndLetGo() {
        start(["--look-ui-fixture"]); app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["item.Pictures"].firstMatch.waitForExistence(timeout: 60)); wait(3)
        open("Pictures")
        func landscape(_ index: Int) -> XCUICoordinate { app.descendants(matching: .any)["item.Landscape \(index).jpg"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
        func swipe(_ first: Int, _ last: Int) { landscape(first).press(forDuration: 0.02, thenDragTo: landscape(last), withVelocity: 500, thenHoldForDuration: 0.2); settle() }
        func chosen(_ count: Int, _ step: String) { XCTAssertTrue(app.staticTexts["\(count) Selected"].firstMatch.waitForExistence(timeout: 4), step); shoot(step) }
        for look in ["1", "2"] {
            useLayout(look == "1" ? "Icons" : "List")
            if look == "1" {
                // Keep the swipe clear of the floating selection bar at the bottom.
                app.collectionViews["explorer.items"].firstMatch.swipeUp()
                settle()
            }
            let one = find("item.Landscape 1.jpg").element.frame
            let three = find("item.Landscape 3.jpg").element.frame
            if look == "1" { XCTAssertGreaterThan(three.minX, one.maxX) }
            else { XCTAssertGreaterThan(three.minY, one.maxY) }
            tap("explorer.select")
            if look == "1" {
                swipe(1, 3); chosen(3, "icons: a swipe chooses")
                swipe(2, 3); chosen(1, "icons: begun on a chosen one it lets go")
                swipe(4, 1); chosen(4, "icons: over a chosen one it chooses")
            } else {
                // A lateral start belongs to the explicit one-finger List sweep; a straight vertical start scrolls.
                func across(_ first: Int, _ last: Int) {
                    let from = app.descendants(matching: .any)["item.Landscape \(first).jpg"].firstMatch, to = app.descendants(matching: .any)["item.Landscape \(last).jpg"].firstMatch
                    from.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).press(forDuration: 0.02, thenDragTo: to.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)), withVelocity: 500, thenHoldForDuration: 0.2); settle()
                }
                across(1, 3); chosen(3, "list: a swipe chooses")
                across(1, 2); chosen(1, "list: begun on a chosen one it lets go")
                let top = find("item.Landscape 1.jpg").element, y = top.frame.midY
                swipe(3, 1)
                chosen(1, "list: a vertical swipe does not change selection")
                XCTAssertTrue(!top.exists || top.frame.midY < y - 20, "the vertical swipe scrolls the list")
            }
            tap("explorer.done")
        }
    }
}
