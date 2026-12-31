import XCTest

/// Real touches and accessibility geometry, not a second implementation of the app's layout.
/// Paused/settled states have deterministic geometry; screenshots give the reviewer the visual context.
@MainActor final class MediaControlDesignUITests: XCTestCase {
    private func byID(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func launch(_ fixture: String, options: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [fixture, "--still-ui"] + options
        app.launch()
        return app
    }

    private func window(_ app: XCUIApplication) -> CGRect {
        app.windows.allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? app.frame
    }

    private func until(_ description: String, timeout: TimeInterval = 12, file: StaticString = #filePath,
                       line: UInt = #line, _ condition: @escaping () -> Bool) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed, description, file: file, line: line)
    }

    private func tap(_ control: XCUIElement, timeout: TimeInterval = 12, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(control.waitForExistence(timeout: timeout), "Missing \(control.identifier)", file: file, line: line)
        until("Control cannot be tapped: \(control.identifier)", timeout: timeout, file: file, line: line) {
            control.exists && control.isEnabled && control.isHittable
        }
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func shot(_ title: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = title
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Check actual accessibility targets rather than SF Symbol glyph bounds. A few native
    /// toolbar points can be lost to optical insets; no narrow-screen-specific pixel coordinates.
    private func clear(_ controls: [XCUIElement], in area: CGRect, minSide: CGFloat = 0,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(area.isEmpty, file: file, line: line)
        for control in controls {
            XCTAssertTrue(control.exists, "Missing control \(control.identifier)", file: file, line: line)
            XCTAssertTrue(control.isHittable, "Covered target \(control.identifier)", file: file, line: line)
            let frame = control.frame
            XCTAssertFalse(frame.isEmpty, "No target \(control.identifier)", file: file, line: line)
            XCTAssertTrue(area.insetBy(dx: -3, dy: -3).contains(frame), "Offscreen \(control.identifier): \(frame) in \(area)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), minSide, "Tiny target \(control.identifier)", file: file, line: line)
        }
        for i in controls.indices {
            for j in controls.indices where j > i {
                let intersection = controls[i].frame.intersection(controls[j].frame)
                XCTAssertTrue(intersection.isNull || intersection.width <= 3 || intersection.height <= 3,
                              "\(controls[i].identifier) overlaps \(controls[j].identifier): \(intersection)", file: file, line: line)
            }
        }
    }

    private func settled(_ e: XCUIElement) {
        var last: CGRect?, consistent = 0
        until("The transition did not settle for \(e.identifier)") {
            // Read one current frame per sample. Separate exists/frame/frame queries
            // can use the entire deadline even when the visible row is perfectly still.
            guard let snapshot = try? e.snapshot(), !snapshot.frame.isEmpty else {
                last = nil; consistent = 0; return false
            }
            let now = snapshot.frame
            if let last, abs(now.minX - last.minX) <= 2, abs(now.minY - last.minY) <= 2,
               abs(now.width - last.width) <= 2, abs(now.height - last.height) <= 2 {
                consistent += 1
            } else { consistent = 0 }
            last = now
            return consistent >= 2
        }
    }

    /// The saved group is a native button. Prove its identity and use that same
    /// observation as geometry sample one, rather than traversing an Any query
    /// and then building three more descendant snapshots inside the deadline.
    private func settledSavedGroup(_ group: XCUIElement, id: String) throws {
        let first = try group.snapshot()
        XCTAssertEqual(first.elementType, .button)
        XCTAssertEqual(first.identifier, id)
        XCTAssertFalse(first.frame.isEmpty)
        let start = ProcessInfo.processInfo.systemUptime
        let budget: TimeInterval = 12
        var previous = first.frame, matches = 0
        var trace = ["0s: \(previous)"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = group.frame
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            trace.append("\(elapsed)s: \(frame)")
            let stable = !previous.isEmpty && !frame.isEmpty
                && abs(frame.minX - previous.minX) <= 2 && abs(frame.minY - previous.minY) <= 2
                && abs(frame.width - previous.width) <= 2 && abs(frame.height - previous.height) <= 2
            previous = frame
            matches = stable ? matches + 1 : 0
            return matches >= 2 && elapsed <= budget
        }, object: nil)
        let result = XCTWaiter.wait(for: [ready], timeout: budget)
        XCTAssertEqual(result, .completed, "\(id) did not produce three settled native frame readings: \(trace)")
    }

    private func sameFrame(_ a: CGRect, _ b: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.minX, b.minX, accuracy: 3, message, file: file, line: line)
        XCTAssertEqual(a.minY, b.minY, accuracy: 3, message, file: file, line: line)
        XCTAssertEqual(a.width, b.width, accuracy: 3, message, file: file, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: 3, message, file: file, line: line)
    }

    private func controls(_ canvas: XCUIElement, _ app: XCUIApplication) {
        let close = byID("player.close", app)
        XCTAssertTrue(canvas.waitForExistence(timeout: 80))
        if !close.exists { canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38)).tap() }
        XCTAssertTrue(close.waitForExistence(timeout: 12))
    }

    private func paused(_ app: XCUIApplication, name: String) -> XCUIElement {
        let canvas = byID("player.canvas." + name, app)
        controls(canvas, app)
        let play = byID("player.play", app), position = byID("player.timeline", app)
        for _ in 0..<4 {
            controls(canvas, app)
            if play.exists && play.label == "Pause" { tap(play) }
            if play.exists && play.label == "Play" { break }
        }
        until("The transport did not pause") { play.exists && play.label == "Play" && play.isEnabled }
        until("No usable playback clock for \(name)", timeout: 20) { position.exists && position.isEnabled && self.seconds(position) != nil }
        return canvas
    }

    /// The real native precise timeline describes its whole seconds in spoken units.
    private func seconds(_ e: XCUIElement) -> Int? {
        guard e.exists, let value = e.value as? String else { return nil }
        let words = value.lowercased().split { !$0.isLetter && !$0.isNumber }
        var count = 0, valid = false
        for (number, unit) in zip(words, words.dropFirst()) {
            guard let n = Int(number) else { continue }
            if unit.hasPrefix("hour") { count += 3600 * n; valid = true }
            else if unit.hasPrefix("minute") { count += 60 * n; valid = true }
            else if unit.hasPrefix("second") { count += n; valid = true }
        }
        return valid ? count : nil
    }

    private func clock(_ timeline: XCUIElement, at fraction: CGFloat) {
        XCTAssertTrue(timeline.isHittable && timeline.isEnabled)
        timeline.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).tap()
    }

    private func enter(_ name: String, _ app: XCUIApplication, folder: Bool = false) {
        // The native collection can have a fully visible, enabled cell while
        // XCTest's floating corner main window denies its AX hit point. Only
        // the item-opening helper uses measured real touches; all player and
        // editor controls retain the strict hittability/geometry checks.
        let collection = app.collectionViews["explorer.items"].firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: 60), "No native explorer listing")
        let id = "item." + name, matches = collection.cells.matching(identifier: "item." + name)
        let cell = matches.firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 60), "Missing native row \(id)")
        XCTAssertEqual(matches.count, 1, "Ambiguous native row \(id)")
        until("Native row not ready: \(id)") { cell.exists && cell.isEnabled }
        let screen = app.frame, viewport = collection.frame.intersection(window(app)), bounds = cell.frame
        XCTAssertFalse(bounds.isEmpty || viewport.isEmpty, "Empty native row \(id)")
        XCTAssertTrue(viewport.insetBy(dx: -2, dy: -2).contains(bounds), "Clipped native row \(id): \(bounds) in \(viewport)")
        let hit = cell.isHittable
        print("Media navigation \(id) AX isHittable=\(hit) row=\(bounds) viewport=\(viewport)")
        if !hit { shot("Visible native row with no AX hit point: \(id)") }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: bounds.midX - screen.minX, dy: bounds.midY - screen.minY)).tap()
        if folder { XCTAssertTrue(app.navigationBars[name].firstMatch.waitForExistence(timeout: 10), "Opening \(name) did not enter that folder") }
    }

    private func workspaceFolder(_ app: XCUIApplication) {
        let canvas = byID("player.canvas.Clip 1.mp4", app)
        controls(canvas, app)
        tap(byID("player.close", app))
        XCTAssertTrue(canvas.waitForNonExistence(timeout: 12), "Closing Clip 1 must reveal the actual library")
        enter("Projects", app, folder: true)
        enter("Workspace fixtures", app, folder: true)
    }

    func testVideoTransportGeometryAndActionsSurviveHideRevealAndTimelineDrag() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        let canvas = paused(app, name: "Clip 1.mp4")
        let ids = ["player.close", "player.picture", "player.more", "player.speed", "player.loop",
                   "player.back", "player.play", "player.forward", "player.sound", "player.fill", "frame.mode"]
        let buttons = ids.map { byID($0, app) }
        let position = byID("player.timeline", app)
        settled(canvas); shot("Paused video, initial transport")
        clear(buttons, in: window(app), minSide: 40)
        let corner = byID("explorer.browser", app)
        let visibleCorner = corner.exists && corner.isHittable ? [corner] : []
        clear([position] + buttons + visibleCorner, in: window(app))
        let before = buttons.map(\.frame)
        XCTAssertEqual(byID("player.play", app).frame.midX, window(app).midX, accuracy: 12, "Transport should sit in the middle")
        XCTAssertEqual(byID("player.back", app).frame.midY, byID("player.forward", app).frame.midY, accuracy: 3)
        let duration = app.buttons["Duration"].firstMatch
        tap(duration)
        XCTAssertTrue(app.buttons["Time remaining"].firstMatch.waitForExistence(timeout: 8))
        tap(app.buttons["Time remaining"].firstMatch)
        XCTAssertTrue(duration.waitForExistence(timeout: 8))

        clock(position, at: 0.16)
        let at = try XCTUnwrap(seconds(position))
        let start = position.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.5))
        start.press(forDuration: 0.08, thenDragTo: position.coordinate(withNormalizedOffset: CGVector(dx: 0.73, dy: 0.5)),
                    withVelocity: .slow, thenHoldForDuration: 0)
        until("Timeline thumb drag did not really seek") { (self.seconds(position) ?? -1) >= at + 1 }
        let late = try XCTUnwrap(seconds(position))
        tap(byID("player.back", app))
        until("Back button did not seek toward the beginning") { (self.seconds(position) ?? late) < late }
        XCTAssertEqual(byID("player.play", app).label, "Play")

        let surface = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        surface.tap()
        XCTAssertTrue(byID("player.close", app).waitForNonExistence(timeout: 8))
        XCTAssertTrue(position.waitForNonExistence(timeout: 8))
        XCTAssertTrue(canvas.exists); shot("Hidden video controls")
        surface.tap()
        XCTAssertTrue(byID("player.close", app).waitForExistence(timeout: 8))
        settled(byID("player.play", app))
        clear(buttons, in: window(app), minSide: 40)
        for (a, b) in zip(before, buttons.map(\.frame)) { sameFrame(a, b, "Chrome moved after hide/reveal") }
        shot("Restored video chrome after actual user gestures")
    }

    func testABMenuAndFrameToolbarActionsReplaceControlsWithoutOverlap() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        _ = paused(app, name: "Clip 1.mp4")
        let position = byID("player.timeline", app), loop = byID("player.loop", app)
        clock(position, at: 0.16)
        let a = try XCTUnwrap(seconds(position))
        // Two ordinary taps set A and B, respectively; the long press exposes options.
        tap(loop)
        until("The A marker did not appear") { loop.label == "Set loop end" }
        clock(position, at: 0.72)
        tap(loop)
        until("The B marker did not complete the loop") { loop.label == "Clear loop" }
        loop.press(forDuration: 1.1)
        let keepTitle = "Always Loop This Part", fromTitle = "Play from A"
        let persist = app.buttons.matching(NSPredicate(format: "label == %@", keepTitle)).element
        let playFromA = app.buttons.matching(NSPredicate(format: "label == %@", fromTitle)).element
        // Both actions belong to the same presented menu. Two separate fuzzy AX
        // searches can outlast the whole deadline while both are already visible.
        // Observe one native hierarchy per poll and require one of each exact button.
        until("The complete loop menu is missing") {
            guard let tree = try? app.snapshot() else { return false }
            var keepCount = 0, fromCount = 0
            func visit(_ node: any XCUIElementSnapshot) {
                if node.elementType == .button, !node.frame.isEmpty, tree.frame.intersects(node.frame) {
                    if node.label == keepTitle { keepCount += 1 }
                    if node.label == fromTitle { fromCount += 1 }
                }
                for child in node.children { visit(child) }
            }
            visit(tree)
            return keepCount == 1 && fromCount == 1
        }
        clear([persist, playFromA], in: window(app)); shot("Complete A-B options")
        tap(persist)
        if !playFromA.exists { loop.press(forDuration: 1.1) }
        // The other menu action really moves the paused playback to A.
        tap(playFromA)
        until("Play from A did not return to the initial marker") { self.seconds(position).map { abs($0 - a) <= 1 } == true }
        let fromA = try XCTUnwrap(seconds(position))
        XCTAssertEqual(loop.label, "Clear loop")
        // With an active A-B range a seek inside it must still move.
        clock(position, at: 0.5)
        until("Could not seek away from A") { (self.seconds(position) ?? -1) > fromA }
        loop.press(forDuration: 1.1)
        tap(playFromA)
        until("Play from A remained at the later point") { self.seconds(position).map { abs($0 - fromA) <= 1 } == true }
        // Close through the player and reopen from the actual library; the persistent
        // option must restore the complete loop, not merely recolor its current button.
        workspaceFolder(app)
        enter("Clip 1.mp4", app)
        let canvasID = "player.canvas.Clip 1.mp4", viewport = app.frame
        XCTAssertTrue(byID(canvasID, app).waitForExistence(timeout: 15))
        // For the reopened loop's paused setup, witness actual playback and use
        // the normal center double tap independently of the timed transport.
        func visible(_ node: any XCUIElementSnapshot, _ id: String) -> [any XCUIElementSnapshot] {
            var matches: [any XCUIElementSnapshot] = []
            if node.identifier == id, !node.frame.isEmpty, viewport.insetBy(dx: -3, dy: -3).contains(node.frame) { matches.append(node) }
            for child in node.children {
                matches += visible(child, id)
            }
            return matches
        }
        var touchedPause = false, revealed = false
        var previousClock: Int?
        let deadline = Date().addingTimeInterval(12)
        repeat {
            if let tree = try? app.snapshot() {
                let canvases = visible(tree, canvasID)
                guard canvases.count <= 1 else { return XCTFail("Ambiguous reopened canvas") }
                guard let canvas = canvases.first else { continue }
                let plays = visible(tree, "player.play")
                guard plays.count <= 1 else { return XCTFail("Ambiguous reopened Play/Pause") }
                let clocks = visible(tree, "player.timeline")
                guard clocks.count <= 1 else { return XCTFail("Ambiguous reopened clock") }
                var clockNow: Int?
                if let value = clocks.first?.value as? String {
                    let words = value.lowercased().split { !$0.isLetter && !$0.isNumber }
                    for (number, unit) in zip(words, words.dropFirst()) {
                        guard let n = Int(number) else { continue }
                        let factor = unit.hasPrefix("hour") ? 3600 : unit.hasPrefix("minute") ? 60 : unit.hasPrefix("second") ? 1 : 0
                        if factor > 0 { clockNow = (clockNow ?? 0) + n * factor }
                    }
                }
                let advancing = clockNow.map { now in previousClock.map { now > $0 } ?? false } ?? false
                if let clockNow { previousClock = clockNow }
                let playing = plays.first.map { play in
                    play.elementType == .button && play.isEnabled && play.label == "Pause" && canvas.frame.contains(play.frame)
                } ?? advancing
                if playing {
                    let point = CGPoint(x: canvas.frame.midX, y: canvas.frame.minY + canvas.frame.height * 0.38)
                    guard viewport.contains(point) else { return XCTFail("Reopened canvas center is outside the window") }
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).doubleTap()
                    touchedPause = true
                    break
                } else if plays.isEmpty, clocks.isEmpty, !revealed, visible(tree, "player.close").isEmpty {
                    revealed = true
                    app.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: canvas.frame.midX - viewport.minX,
                                             dy: canvas.frame.minY + canvas.frame.height * 0.38 - viewport.minY)).tap()
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < deadline
        guard touchedPause else { return XCTFail("No actual playing witness on the reopened Clip 1") }
        let play = byID("player.play", app)
        until("The single center double tap did not pause the reopened clip") {
            play.exists && play.isEnabled && play.label == "Play" && self.seconds(position) != nil
        }
        let stoppedAt = try XCTUnwrap(seconds(position))
        RunLoop.current.run(until: Date().addingTimeInterval(1.2)) // timeline reports whole seconds
        XCTAssertEqual(play.label, "Play")
        XCTAssertEqual(seconds(position), stoppedAt, "The reopened clip continued moving after Pause")
        until("Always Loop This Part did not survive reopening") { loop.label == "Clear loop" }
        loop.press(forDuration: 1.1)
        tap(app.buttons["Clear Loop"].firstMatch)
        until("Clearing the loop did not reset the transport") { loop.label == "Set loop start" }

        let frameMode = byID("frame.mode", app)
        tap(frameMode)
        let readout = byID("frame.readout", app)
        XCTAssertTrue(readout.waitForExistence(timeout: 8))
        XCTAssertTrue(loop.waitForNonExistence(timeout: 8))
        let first = byID("frame.first", app), next = byID("frame.next", app), previous = byID("frame.previous", app)
        let frameTargets = [first, next, previous, byID("frame.goto", app), byID("player.play", app), frameMode]
        settled(readout)
        clear(frameTargets, in: window(app), minSide: 40)
        tap(first)
        until("First frame not reached") { readout.label.contains("Frame 0 of") }
        tap(next)
        until("Next Frame did not advance") { readout.label.contains("Frame 1 of") }
        tap(previous)
        until("Previous Frame did not return") { readout.label.contains("Frame 0 of") }
        shot("Frame-by-frame controls")
        tap(byID("frame.goto", app))
        let alert = app.alerts["Go to Frame"].firstMatch, field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertEqual(alert.textFields.count, 1)
        XCTAssertEqual(field.value as? String, "0", "Jump must start at the current frame")
        let bounds = field.frame
        XCTAssertTrue(field.isEnabled && !bounds.isEmpty && window(app).contains(bounds))
        // The iPad's floating number pad opens over the insertion point and can
        // hide the field's AX hit point. Touch the trailing end of this field,
        // as in the Go to Page journey, and verify the actual edit before Go.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        field.typeText(XCUIKeyboardKey.delete.rawValue + "5")
        XCTAssertEqual(field.value as? String, "5")
        tap(alert.buttons["Go"].firstMatch)
        XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        until("Go to Frame was ignored") { readout.label.contains("Frame 5 of") }
        tap(frameMode)
        XCTAssertTrue(readout.waitForNonExistence(timeout: 8))
        XCTAssertTrue(loop.waitForExistence(timeout: 8))
        clear([loop, byID("player.play", app), byID("player.fill", app), frameMode], in: window(app), minSide: 40)
    }

    /// A short, independent reproducer for the last action of the full A–B/frame journey.
    /// No A–B setup, test-only app commands, hidden keyboard, or second confirmation tap.
    func testGoToFrameSingleTapWithNumericKeyboardOpenSeeksExactFrame() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        _ = paused(app, name: "Clip 1.mp4")
        tap(byID("frame.mode", app))
        let first = byID("frame.first", app), readout = byID("frame.readout", app)
        tap(first)
        until("Could not establish frame zero before jumping") { readout.exists && readout.label.contains("Frame 0 of") }
        tap(byID("frame.goto", app))

        let alert = app.alerts["Go to Frame"].firstMatch, field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertEqual(alert.textFields.count, 1)
        XCTAssertEqual(field.value as? String, "0")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        field.typeText(XCUIKeyboardKey.delete.rawValue + "5")
        XCTAssertEqual(field.value as? String, "5")

        // One current hierarchy per observation, including the actual digit key inside the
        // visible keyboard. A zero-height keyboard still in the AX tree is not an open pad.
        func evidence(_ title: String) throws -> (keyboard5: Bool, goCount: Int, value: String?, readout: String?) {
            let tree = try app.snapshot(), screen = tree.frame
            var entries: [String] = [], keyboard5 = false, goCount = 0, value: String?, text: String?
            func visit(_ node: any XCUIElementSnapshot, inAlert: Bool = false, inKeyboard: CGRect? = nil) {
                let area = node.frame.intersection(screen)
                guard !area.isNull && !area.isEmpty else {
                    // Some intermediary accessibility containers have zero size, not their children.
                    for child in node.children { visit(child, inAlert: inAlert, inKeyboard: inKeyboard) }
                    return
                }
                let isAlert = node.elementType == .alert && node.label == "Go to Frame"
                let alertAncestor = inAlert || isAlert
                let keyboard = node.elementType == .keyboard ? area : inKeyboard
                let five = node.elementType == .key && node.label == "5"
                if let keyboard, five, node.isEnabled, keyboard.contains(CGPoint(x: area.midX, y: area.midY)) {
                    keyboard5 = true
                }
                if alertAncestor && node.elementType == .button && node.label == "Go" && node.isEnabled { goCount += 1 }
                if alertAncestor && node.elementType == .textField { value = node.value as? String }
                if node.identifier == "frame.readout" { text = node.label }
                if isAlert || node.elementType == .keyboard || (keyboard != nil && five)
                    || (alertAncestor && (node.elementType == .textField || node.elementType == .button))
                    || node.identifier == "frame.readout" {
                    entries.append("\(node.elementType.rawValue) \(node.identifier) \(node.label) \(node.frame) enabled=\(node.isEnabled)")
                }
                for child in node.children { visit(child, inAlert: alertAncestor, inKeyboard: keyboard) }
            }
            visit(tree)
            let record = "\(title): viewport=\(screen) field=\(value ?? "absent") numericKeyboard5=\(keyboard5) " +
                "enabledGo=\(goCount) readout=\(text ?? "absent")\n" + entries.joined(separator: "\n")
            print(record)
            let note = XCTAttachment(string: record); note.name = title; note.lifetime = .keepAlways; add(note)
            shot(title)
            return (keyboard5, goCount, value, text)
        }

        let before = try evidence("Before the single Go touch")
        XCTAssertTrue(before.keyboard5, "The open on-screen keyboard must expose its visible 5 key")
        XCTAssertEqual(before.value, "5"); XCTAssertEqual(before.goCount, 1)
        let go = alert.buttons["Go"].firstMatch
        XCTAssertTrue(go.isHittable)
        go.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let dismissed = alert.waitForNonExistence(timeout: 8)
        let sought = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            readout.exists && readout.label.contains("Frame 5 of")
        }, object: nil)
        let arrived = XCTWaiter.wait(for: [sought], timeout: 5) == .completed
        let after = try evidence("After the single Go touch")
        XCTAssertTrue(dismissed && arrived,
                      "One touch must dismiss and seek: dismissed=\(dismissed), reachedFive=\(arrived), finalReadout=\(after.readout ?? "absent")")
    }

    func testPhotoViewerZoomFillAndRotationKeepChromeReachable() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        workspaceFolder(app); enter("Photo 1.png", app)
        let canvas = byID("player.canvas.Photo 1.png", app)
        controls(canvas, app)
        let close = byID("player.close", app), more = byID("player.more", app), picture = byID("player.picture", app), fill = byID("player.fill", app)
        let targets = [close, more, picture, fill]
        settled(canvas); clear(targets, in: window(app), minSide: 40); shot("Photo viewer before zoom")
        let initialFill = fill.label
        tap(fill)
        until("Fit/Fill ignored the first touch") { fill.label != initialFill }
        tap(fill)
        until("Fit/Fill ignored the second touch") { fill.label == initialFill }
        canvas.pinch(withScale: 1.65, velocity: 1.2)
        let reset = byID("player.zoom", app)
        XCTAssertTrue(reset.waitForExistence(timeout: 10), "The pinch did not zoom the photo")
        clear(targets + [reset], in: window(app), minSide: 40)
        tap(reset)
        XCTAssertTrue(reset.waitForNonExistence(timeout: 8))
        let before = fill.frame
        XCUIDevice.shared.orientation = .portrait
        until("Photo player did not rotate") { let w = self.window(app); return w.height > w.width }
        controls(canvas, app); settled(fill)
        clear(targets, in: window(app), minSide: 40); shot("Portrait photo toolbar")
        XCUIDevice.shared.orientation = .landscapeLeft
        until("Photo player did not return to landscape") { let w = self.window(app); return w.width > w.height }
        controls(canvas, app); settled(fill)
        clear(targets, in: window(app), minSide: 40)
        sameFrame(before, fill.frame, "Returning to the original orientation moved the photo toolbar")
        tap(close)
        XCTAssertTrue(canvas.waitForNonExistence(timeout: 12))
        XCTAssertTrue(byID("item.Photo 1.png", app).exists)
    }

    func testAudioUsesSameUsableTransportMuteSpeedAndRemainingTime() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        // Repeat One keeps this six-second generated tone on screen while a cold simulator opens the player.
        // This is the same launch-domain preference that the Settings picker controls.
        let app = launch("--look-ui-fixture", options: ["-defaultRepeat", "one"])
        enter("Music", app, folder: true); enter("Evening song 4.wav", app)
        let canvas = paused(app, name: "Evening song 4.wav")
        let ids = ["player.close", "player.more", "player.speed", "player.loop", "player.back", "player.play", "player.forward", "player.sound"]
        let buttons = ids.map { byID($0, app) }, position = byID("player.timeline", app)
        settled(canvas); clear(buttons, in: window(app), minSide: 40); clear([position] + buttons, in: window(app))
        XCTAssertEqual(byID("player.play", app).frame.midX, window(app).midX, accuracy: 12)
        XCTAssertFalse(byID("player.fill", app).exists, "Audio has no video Fill command")
        let sound = byID("player.sound", app), before = try XCTUnwrap(sound.value as? String)
        XCTAssertTrue(["On", "Off"].contains(before))
        tap(sound)
        until("The sound button never changed state") { (sound.value as? String) == (before == "On" ? "Off" : "On") }
        tap(sound)
        until("The original sound state could not be restored") { (sound.value as? String) == before }
        let speed = byID("player.speed", app), rate = try XCTUnwrap(speed.value as? String)
        tap(speed)
        // The hidden keyboard shortcut buttons can keep the same Faster and
        // Slower labels after the real popover is gone. Scope these commands
        // to their actual native controls inside the visible Speed panel.
        let popover = app.popovers.firstMatch
        let plus = popover.buttons.matching(identifier: "plus"), minus = popover.buttons.matching(identifier: "minus")
        let faster = plus.firstMatch, slower = minus.firstMatch
        func requireSpeedPanel() {
            until("The actual speed panel did not open") { popover.exists && faster.exists && slower.exists }
            XCTAssertEqual(app.popovers.count, 1)
            XCTAssertEqual(plus.count, 1)
            XCTAssertEqual(minus.count, 1)
            XCTAssertEqual(faster.label, "Faster")
            XCTAssertEqual(slower.label, "Slower")
            XCTAssertTrue(popover.frame.contains(faster.frame) && popover.frame.contains(slower.frame))
        }
        requireSpeedPanel()
        clear([faster, slower], in: window(app)); shot("Audio speed controls")
        // Tapping away, rather than pressing Escape, exercises popover dismissal and hit routing.
        func dismissSpeed() throws {
            XCTAssertTrue(popover.waitForExistence(timeout: 8))
            let area = canvas.frame.intersection(window(app)).insetBy(dx: 16, dy: 32)
            let panel = popover.frame
            XCTAssertFalse(area.isEmpty)
            XCTAssertFalse(panel.isEmpty)
            let positions = [CGPoint(x: area.minX, y: area.midY), CGPoint(x: area.maxX, y: area.midY),
                             CGPoint(x: area.midX, y: area.minY), CGPoint(x: area.midX, y: area.maxY)]
            let point = try XCTUnwrap(positions.first { !panel.insetBy(dx: -12, dy: -12).contains($0) },
                                      "No visible dismissal point outside speed popover \(panel) in \(area)")
            let frame = app.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - frame.minX, dy: point.y - frame.minY)).tap()
            XCTAssertTrue(popover.waitForNonExistence(timeout: 8), "The actual Speed popover did not dismiss")
        }
        tap(faster); try dismissSpeed()
        until("Faster did not change the visible rate") { (speed.value as? String).map { $0 != rate && !$0.isEmpty } == true }
        tap(speed); requireSpeedPanel(); tap(slower); try dismissSpeed()
        until("The speed panel left a changed rate after opposite steps") { (speed.value as? String) == rate }
        clock(position, at: 0.62)
        until("The sound's position remained at the beginning") { (self.seconds(position) ?? 0) >= 2 }
        tap(byID("player.back", app))
        until("The back button did not return the sound to the start") { self.seconds(position) == 0 }
        tap(app.buttons["Duration"].firstMatch)
        XCTAssertTrue(app.buttons["Time remaining"].firstMatch.waitForExistence(timeout: 8))
        tap(app.buttons["Time remaining"].firstMatch)
        settled(byID("player.play", app)); clear(buttons, in: window(app), minSide: 40)
        shot("Audio transport after control actions")
        tap(byID("player.close", app)); XCTAssertTrue(canvas.waitForNonExistence(timeout: 10))
        XCTAssertTrue(byID("item.Evening song 4.wav", app).exists)
    }

    func testPictureSizeDockDividerAndReturningFromFullScreenRetainActionableControls() {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        _ = paused(app, name: "Clip 1.mp4"); tap(byID("player.picture", app))
        let picture = byID("picture.canvas.Clip 1.mp4", app)
        XCTAssertTrue(picture.waitForExistence(timeout: 12))
        let more = byID("picture.more.Clip 1.mp4", app), close = byID("picture.close.Clip 1.mp4", app)
        func reveal() {
            if !more.exists { picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap() }
            XCTAssertTrue(more.waitForExistence(timeout: 8))
        }
        func size(_ name: String) {
            reveal(); tap(more); tap(app.buttons["Size"].firstMatch); tap(app.buttons[name].firstMatch)
            settled(picture)
        }
        size("Medium"); let medium = picture.frame
        size("Large")
        until("The size choice did not enlarge the picture") { picture.frame.width > medium.width + 20 }
        reveal(); clear([more, close], in: picture.frame, minSide: 40)
        shot("Large floating picture and chrome")
        size("Medium")
        until("Medium did not shrink the picture") { abs(picture.frame.width - medium.width) < 8 }

        reveal(); tap(more); tap(app.buttons["Dock Left"].firstMatch)
        let divider = byID("dock.divider.leading", app), items = byID("item.Projects", app)
        until("The dock did not settle at the leading edge") { divider.exists && picture.frame.minX <= self.window(app).minX + 3 }
        settled(picture)
        XCTAssertTrue(items.waitForExistence(timeout: 8))
        XCTAssertGreaterThanOrEqual(items.frame.minX + 3, picture.frame.maxX, "Explorer was left beneath the dock")
        let wide = picture.frame.width
        XCTAssertTrue(divider.isHittable)
        let grip = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.08, thenDragTo: grip.withOffset(CGVector(dx: -65, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        until("Dock divider did not shrink the pane") { picture.frame.width < wide - 18 }
        settled(picture); reveal()
        // In the resized leading dock, XCTest can deny a hit point for
        // either visible native chrome button. Require both complete,
        // separate targets in a current snapshot. Exercise each using its
        // measured center at the point the original sequence calls for it.
        func measuredDockControls() -> (screen: CGRect, options: CGRect, close: CGRect)? {
            let screen = app.frame
            guard let tree = try? app.snapshot(), !screen.isEmpty else {
                XCTFail("No current resized dock geometry"); return nil
            }
            func matches(_ node: any XCUIElementSnapshot, _ id: String) -> [any XCUIElementSnapshot] {
                var found: [any XCUIElementSnapshot] = []
                if node.identifier == id, !node.frame.isEmpty,
                   screen.insetBy(dx: -3, dy: -3).contains(node.frame) { found.append(node) }
                for child in node.children { found += matches(child, id) }
                return found
            }
            func one(_ id: String) -> (any XCUIElementSnapshot)? {
                let found = matches(tree, id)
                return found.count == 1 ? found.first : nil
            }
            guard let dock = one("picture.canvas.Clip 1.mp4"),
                  let divider = one("dock.divider.leading"), let explorer = one("item.Projects"),
                  let options = one("picture.more.Clip 1.mp4"), let close = one("picture.close.Clip 1.mp4"),
                  options.elementType == .button, options.isEnabled, options.label == "Picture Options",
                  close.elementType == .button, close.isEnabled, close.label == "Close Clip 1.mp4" else {
                XCTFail("Current resized dock is missing unique native geometry or an enabled chrome button"); return nil
            }
            for (target, other) in [(options, close), (close, options)] {
                XCTAssertGreaterThanOrEqual(min(target.frame.width, target.frame.height), 40)
                XCTAssertTrue(screen.contains(target.frame) && dock.frame.insetBy(dx: -3, dy: -3).contains(target.frame))
                for neighbor in [other.frame, explorer.frame, divider.frame] {
                    let overlap = target.frame.intersection(neighbor)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3,
                                  "\(target.label) overlaps another visible target: \(overlap)")
                }
            }
            XCTAssertGreaterThanOrEqual(explorer.frame.minX + 3, dock.frame.maxX)
            XCTAssertTrue(matches(tree, "library.lock").isEmpty, "The public fixture must not have an active lock")
            return (screen, options.frame, close.frame)
        }
        XCTAssertGreaterThanOrEqual(items.frame.minX + 3, picture.frame.maxX)
        shot("Resized dock with explorer clear")
        reveal()
        guard let controls = measuredDockControls() else { return }
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: controls.options.midX - controls.screen.minX,
                                 dy: controls.options.midY - controls.screen.minY)).tap()
        let fullScreen = app.buttons["Full Screen"].firstMatch
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 10), "The actual resized dock Options touch did not open the menu")
        tap(fullScreen)
        let full = paused(app, name: "Clip 1.mp4"), fullClose = byID("player.close", app)
        XCTAssertEqual(fullClose.label, "Back to Picture")
        clear([fullClose, byID("player.more", app), byID("player.play", app)], in: window(app), minSide: 40)
        tap(fullClose)
        XCTAssertTrue(full.waitForNonExistence(timeout: 10)); XCTAssertTrue(picture.waitForExistence(timeout: 12))
        settled(picture); reveal()
        guard let returned = measuredDockControls() else { return }
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: returned.close.midX - returned.screen.minX,
                                 dy: returned.close.midY - returned.screen.minY)).tap()
        XCTAssertTrue(picture.waitForNonExistence(timeout: 10)); XCTAssertTrue(divider.waitForNonExistence(timeout: 10))
        XCTAssertTrue(byID("item.Projects", app).waitForExistence(timeout: 8))
    }

    func testGroupManagerCoverSheetHasReachableActionsAndReturnsToGroup() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--workspace-ui-fixture")
        _ = paused(app, name: "Clip 1.mp4"); tap(byID("player.picture", app))
        XCTAssertTrue(byID("picture.canvas.Clip 1.mp4", app).waitForExistence(timeout: 12))
        // The public fixture's transparent corner window can deny an XCTest hit
        // point for this visible toolbar button. Touch the measured native target
        // and verify its real sheet opened, as in the saved-group shelf journey.
        let matches = app.buttons.matching(identifier: "pictureGroups.open"), button = matches.firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(button.label, "Picture groups")
        XCTAssertTrue(button.isEnabled)
        XCTAssertFalse(byID("library.lock", app).exists, "Do not touch through an active lock")
        let screen = app.frame, bounds = button.frame
        XCTAssertFalse(bounds.isEmpty)
        XCTAssertTrue(screen.contains(bounds), "The Picture groups button is offscreen")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: bounds.midX - screen.minX, dy: bounds.midY - screen.minY)).tap()
        XCTAssertTrue(byID("panel.done", app).waitForExistence(timeout: 10), "Picture Groups did not open")
        tap(byID("pictureGroups.save", app))
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let name = try XCTUnwrap(field.value as? String)
        XCTAssertFalse(name.isEmpty)
        tap(app.alerts.buttons["Save"])
        let groupID = "pictureGroups.group." + name
        // XCTest's generic identifier matcher also asks for title, label, value and
        // placeholder. These controls expose one exact AX identifier/label each.
        let group = app.buttons.matching(NSPredicate(format: "identifier == %@", groupID)).element
        let edit = app.buttons.matching(NSPredicate(format: "label == %@", "Edit " + name)).element
        XCTAssertTrue(group.waitForExistence(timeout: 12)); XCTAssertTrue(edit.waitForExistence(timeout: 10))
        try settledSavedGroup(group, id: groupID)
        clear([group, edit], in: window(app)); shot("Group row and separate edit target")
        tap(edit)
        let detail = byID("pictureGroup.name", app), cover = app.buttons["Edit Cover…"].firstMatch, mosaic = app.buttons["Use Mosaic"].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCTAssertEqual(detail.value as? String, name)
        for _ in 0..<4 where !cover.isHittable { app.swipeUp() }
        clear([cover, mosaic], in: window(app)); shot("Group cover actions")
        tap(cover)
        let preview = byID("thumbnail.preview", app), save = byID("thumbnail.save", app), cancel = byID("panel.cancel", app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        until("Group cover could not be saved", timeout: 25) { save.exists && save.isEnabled }
        settled(preview)
        clear([preview, save, cancel], in: window(app)); shot("Group cover framing bounds and Save")
        tap(app.buttons["Still"].firstMatch); tap(save)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertTrue(cover.waitForExistence(timeout: 8))
        tap(mosaic)
        XCTAssertTrue(cover.exists && cover.isEnabled)
        // A new transition back to the shared cover editor still works after clearing the custom picture.
        tap(cover)
        XCTAssertTrue(preview.waitForExistence(timeout: 12)); tap(cancel)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertTrue(cover.waitForExistence(timeout: 8)); shot("Back at the group after closing the editor")
    }

    func testThumbnailEditorVideoFrameAndStillControlsHaveStableLayoutAndRealActions() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch("--look-ui-fixture")
        enter("Films", app, folder: true)
        // The lifted grid preview costs four 60s XCTest animation-idle waits. Use
        // the same real owner's Picture action from the normal selection toolbar.
        let clip = app.collectionViews["explorer.items"].cells["item.Clip 1.mp4"].firstMatch
        let select = app.buttons["explorer.select"].firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 8)); select.tap()
        XCTAssertTrue(app.buttons["explorer.done"].firstMatch.waitForExistence(timeout: 8))
        enter("Clip 1.mp4", app)
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
        let viewport = app.frame
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "More")).allElementsBoundByIndex.filter {
            let frame = $0.frame
            return $0.isEnabled && !frame.isEmpty && viewport.contains(frame) && frame.midY > viewport.midY
        }
        XCTAssertEqual(more.count, 1, "Expected one bottom action menu for the selected Clip 1")
        try XCTUnwrap(more.first).tap()
        let group = app.buttons["Picture"].firstMatch, choosePicture = app.buttons["Choose Picture…"].firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 8)); group.tap()
        XCTAssertTrue(choosePicture.waitForExistence(timeout: 8)); choosePicture.tap()
        let preview = byID("thumbnail.preview", app), save = byID("thumbnail.save", app), cancel = byID("panel.cancel", app)
        let play = byID("thumbnail.play", app), frameMode = byID("thumbnail.frames", app)
        let previous = app.buttons["Previous Frame"].firstMatch, next = app.buttons["Next Frame"].firstMatch
        let still = app.buttons["Still"].firstMatch, live = app.buttons["Live"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        until("Thumbnail was never ready", timeout: 25) { save.exists && save.isEnabled }
        // Measure each actual visible target once per state. Re-querying both frames
        // for every pair used most of a minute per pass and compared different instants.
        // Hittability remains a live check; each pair still uses the same 3pt threshold.
        @discardableResult
        func measuredChrome(_ controls: [XCUIElement], in area: CGRect) throws -> [CGRect] {
            XCTAssertFalse(area.isEmpty)
            var frames: [CGRect] = []
            var names: [String] = []
            for control in controls {
                let snapshot = try control.snapshot() // missing elements throw
                let box = snapshot.frame, id = snapshot.identifier
                XCTAssertTrue(control.isHittable, "Covered target \(id)")
                XCTAssertFalse(box.isEmpty, "No target \(id)")
                XCTAssertTrue(area.insetBy(dx: -3, dy: -3).contains(box), "Offscreen \(id): \(box) in \(area)")
                for (prior, name) in zip(frames, names) {
                    let overlap = prior.intersection(box)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3,
                                  "\(name) overlaps \(id): \(overlap)")
                }
                frames.append(box); names.append(id)
            }
            return frames
        }
        settled(preview)
        let initial = try measuredChrome([preview, save, cancel, play, frameMode, previous, next, still, live], in: window(app))
        let square = try XCTUnwrap(initial.first)
        XCTAssertGreaterThan(min(square.width, square.height), 140)
        shot("Thumbnail preview, transport and crop tools")
        let tools = byID("thumbnail.framingTools", app)
        XCTAssertTrue(tools.waitForExistence(timeout: 8))
        let toolsFrame = try tools.snapshot().frame
        XCTAssertFalse(toolsFrame.isEmpty)
        let overlap = square.intersection(toolsFrame)
        XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                      "The crop target extends into the framing controls: \(square) vs \(toolsFrame)")
        func zoomPercent() -> Int? {
            guard let value = preview.value as? String else { return nil }
            return Int(value.compactMap(\.wholeNumberValue).map(String.init).joined())
        }
        XCTAssertEqual(zoomPercent(), 100)
        preview.pinch(withScale: 0.55, velocity: -1.3)
        until("An actual inward pinch must zoom out below aspect fill") {
            guard let percent = zoomPercent() else { return false }
            return (1..<100).contains(percent)
        }
        settled(preview); sameFrame(square, preview.frame, "Cropping must not move the preview's window")
        preview.pinch(withScale: 1.8, velocity: 1.3)
        tap(still)
        tap(frameMode)
        until("Still Frame mode must disable Play") { play.exists && !play.isEnabled }
        until("Frames did not become Video") { frameMode.label == "Video" }
        try measuredChrome([preview, save, cancel, frameMode, previous, next], in: window(app))
        shot("Still frame mode")
        tap(live)
        until("Live Frame mode never became playable", timeout: 30) { play.exists && play.isEnabled && play.label == "Play" }
        let row = byID("thumbnail.frameRow", app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        settled(preview)
        let chrome = [preview, save, cancel, play, frameMode, previous, next], area = window(app)
        let chromeFrames = try measuredChrome(chrome, in: area)
        // The strip is a layout/scroll region. Its individual frame buttons own the taps.
        // Keep the entire strip's clearance checks; measure and actually use its touch targets.
        let strip = try row.snapshot().frame
        XCTAssertFalse(strip.isEmpty)
        XCTAssertTrue(area.insetBy(dx: -3, dy: -3).contains(strip), "Clipped frame strip: \(strip) in \(area)")
        for (control, box) in zip(chrome, chromeFrames) {
            let overlap = strip.intersection(box)
            XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3,
                          "Frame strip overlaps \(control.identifier): \(overlap)")
        }
        let frameButtons = (0..<5).map { app.buttons["thumbnail.frame.\($0)"].firstMatch }
        var cellFrames: [CGRect] = [], selected: [Int] = []
        for (index, button) in frameButtons.enumerated() {
            let cell = try button.snapshot()
            XCTAssertEqual(cell.label, "Frame \(index + 1) of 5")
            XCTAssertTrue(cell.isEnabled && button.isHittable, "Covered/disabled frame \(index + 1)")
            let box = cell.frame
            XCTAssertGreaterThanOrEqual(min(box.width, box.height), 44)
            XCTAssertTrue(strip.insetBy(dx: -3, dy: -3).contains(box), "Clipped frame \(index + 1): \(box) in \(strip)")
            for other in cellFrames {
                let overlap = box.intersection(other)
                XCTAssertTrue(overlap.isNull || overlap.width <= 3 || overlap.height <= 3,
                              "Overlapping frame buttons: \(box) and \(other)")
            }
            cellFrames.append(box)
            if cell.isSelected { selected.append(index) }
        }
        XCTAssertEqual(selected.count, 1, "One paused frame should be selected, found \(selected)")
        let was = try XCTUnwrap(selected.first), choose = was == 0 ? 1 : 0
        frameButtons[choose].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        until("Tapping a different visible frame did not change the selection") {
            frameButtons[choose].isSelected && !frameButtons[was].isSelected
        }
        tap(play)
        until("Live frame transport did not start") { play.label == "Pause" }
        until("The live frame sequence did not advance") { !frameButtons[choose].isSelected }
        tap(play)
        until("Live frame transport did not pause") { play.label == "Play" }
        shot("Live frame mode with sequence paused")
        tap(frameMode)
        until("Video did not return to Frames") { frameMode.label == "Frames" }
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
        settled(preview); try measuredChrome([preview, save, cancel, play, frameMode, previous, next], in: window(app))
        tap(save)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 12)); XCTAssertTrue(clip.exists)
    }
}
