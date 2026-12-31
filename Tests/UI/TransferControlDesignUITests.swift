import UIKit
import XCTest

/// User-facing controls and geometry, using only the app's regular UI and local generated fixtures.
/// Screen captures are evidence for manual visual review, not proof of dynamic animation quality.
@MainActor final class TransferControlDesignUITests: XCTestCase {
    private var app: XCUIApplication!
    private var orientation: UIDeviceOrientation = .unknown
    private let origin = "http://127.0.0.1:8765"

    override func setUp() async throws {
        continueAfterFailure = false
        orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    override func tearDown() async throws {
        app?.terminate()
        if orientation.isPortrait || orientation.isLandscape { XCUIDevice.shared.orientation = orientation }
    }

    private func launch(_ page: String = "/browser-media/page") {
        app = XCUIApplication()
        app.launchArguments = ["--browser-ui-fixture"]
        app.launchEnvironment["FM_BROWSER_URL"] = origin + page
        app.launch()
        XCTAssertTrue(ui("browser.downloads").waitForExistence(timeout: 40))
    }

    private func ui(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label)).firstMatch
    }

    private func matchingRow(_ name: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "download.row", name)).firstMatch
    }

    private func rowCount(_ count: Int, timeout: TimeInterval = 25) {
        let rows = app.descendants(matching: .any).matching(identifier: "download.row")
        let wanted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rows.count == count }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [wanted], timeout: timeout), .completed, "Expected \(count) download rows")
    }

    private func ready(_ target: XCUIElement, timeout: TimeInterval = 12) {
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: timeout), .completed, "Expected hittable \(target)")
    }

    private func actionable(_ target: XCUIElement, timeout: TimeInterval = 12) {
        let available = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: target)
        XCTAssertEqual(XCTWaiter.wait(for: [available], timeout: timeout), .completed, "Expected enabled, hittable \(target)")
    }

    private func tap(_ target: XCUIElement, timeout: TimeInterval = 12) {
        actionable(target, timeout: timeout)
        target.tap()
    }

    private func geometry(_ target: XCUIElement, minimum: CGFloat = 40, file: StaticString = #filePath, line: UInt = #line) {
        ready(target)
        let frame = target.frame, window = app.frame.insetBy(dx: -1, dy: -1)
        XCTAssertFalse(frame.isEmpty, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.height, minimum, "Short hit target: \(target)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.width, minimum, "Narrow hit target: \(target)", file: file, line: line)
        XCTAssertTrue(window.contains(frame), "Clipped control: \(frame), window \(window)", file: file, line: line)
    }

    private func separate(_ a: XCUIElement, _ b: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        ready(a); ready(b)
        let overlap = a.frame.intersection(b.frame)
        XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                      "Competing controls overlap: \(a.frame), \(b.frame)", file: file, line: line)
    }

    private func shoot(_ name: String) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name; capture.lifetime = .keepAlways
        add(capture)
    }

    /// XCTest may report a visible Browser button as nonhittable when the small pinned
    /// corner windows participate in its window arbitration. This exception applies
    /// only to these two browser entry buttons. Require the real touch and panel outcome.
    private enum BrowserEntry: String {
        case downloads = "browser.downloads"
        case detectedMedia = "browser.detectedMedia"
    }

    private func chromeShot(_ title: String) {
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = title; capture.lifetime = .keepAlways
        add(capture)
    }

    private func touchBrowserEntry(_ entry: BrowserEntry, timeout: TimeInterval = 35) {
        let matches = app.buttons.matching(identifier: entry.rawValue)
        let target = matches.firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: timeout))
        XCTAssertEqual(matches.count, 1, "Expected one browser entry button")
        XCTAssertTrue(target.isEnabled)
        let frame = target.frame
        // Do not use the small pinned corner window that XCTest can designate Main.
        guard let content = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window"); return }
        let viewport = content.frame
        XCTAssertGreaterThanOrEqual(frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(frame.height, 43.5)
        XCTAssertFalse(frame.isEmpty || frame.isInfinite || frame.isNull)
        XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(frame))
        let peers = [
            "browser.back", "browser.forward", "browser.sessions", "browser.siteControls",
            "browser.addressLabel", "browser.reload", "browser.downloads", "browser.detectedMedia",
            "browser.actions", "browser.newTab", "browser.files", "library.lock"
        ]
        for id in peers where id != entry.rawValue {
            let peer = app.buttons[id].firstMatch
            if peer.exists && !peer.frame.isEmpty {
                let overlap = frame.intersection(peer.frame)
                XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                              "Browser button overlaps \(id): \(frame), \(peer.frame)")
            }
        }
        if !target.isHittable {
            let report = XCTAttachment(string: "AX says nonhittable before actual touch. Window \(viewport) / target \(frame)\n" + target.debugDescription)
            report.name = "AX hit diagnostic for \(entry.rawValue)"
            report.lifetime = .keepAlways
            add(report)
        }
        chromeShot("Before measured browser touch: " + entry.rawValue)
        // A single physical touch; no retries or accessibility invocation. The caller
        // must establish that the requested panel appeared as a result.
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
    }

    private func openDownloads() {
        if !ui("downloads.menu").exists {
            touchBrowserEntry(.downloads)
            XCTAssertTrue(ui("downloads.menu").waitForExistence(timeout: 20), "Touch must actually open downloads")
            XCTAssertTrue(ui("browser.downloadURL").waitForExistence(timeout: 12), "The downloads address field must appear")
            chromeShot("After measured touch: downloads panel")
        }
        ready(ui("downloads.menu"))
    }

    private func menu(_ title: String) {
        tap(ui("downloads.menu"))
        tap(button(title))
    }

    // UIKit's grouped toolbar reports the individual 36pt painted content in AX.
    // A 44pt touch area still has to fit the navigation bar and really receive an edge touch:
    // a screenshot of a larger glass capsule alone does not establish that.
    private enum DownloadBarControl: String {
        case add = "downloads.add"
        case options = "downloads.menu"
        case selectionDone = "downloads.select.done"
        case settingsDone = "panel.done"
        case heldDetailsMore = "More"

        var title: String {
            switch self {
            case .add, .options: return "Downloads"
            case .selectionDone: return "Select Downloads"
            case .settingsDone: return "Download Settings"
            case .heldDetailsMore: return "Details"
            }
        }
    }

    private func toolbarEnvelope(_ control: DownloadBarControl, in title: String? = nil) -> CGRect {
        let bar = app.navigationBars[title ?? control.title].firstMatch
        let items = bar.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@",
                                                     control.rawValue, control.rawValue))
        let item = items.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 15))
        XCTAssertEqual(items.count, 1, "Expected one actual item in the named navigation bar")
        geometry(item, minimum: 35.5)
        let f = item.frame
        let envelope = CGRect(x: f.midX - 22, y: f.midY - 22, width: 44, height: 44)
        XCTAssertTrue(bar.frame.contains(envelope), "44pt native toolbar target must fit its bar: \(envelope)")
        XCTAssertTrue(app.frame.contains(envelope))
        return envelope
    }

    private func tapToolbarEdge(_ control: DownloadBarControl) {
        let area = toolbarEnvelope(control)
        let visible = app.navigationBars[control.title].buttons[control.rawValue].firstMatch
        XCTAssertTrue(visible.isEnabled)
        guard let window = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window"); return }
        let point = CGPoint(x: area.midX, y: area.maxY - 1)
        XCTAssertTrue(area.contains(point))
        if visible.frame.height < 42 { XCTAssertFalse(visible.frame.contains(point), "Test the real extension beyond the painted AX rect") }
        // On today's native toolbar, this is beyond its reported painted 36pt rect.
        // If UIKit reports a full 44pt in future, the same touch tests that boundary.
        let report = XCTAttachment(string: "Native painted box \(visible.frame), required 44pt envelope \(area), actual point \(point)")
        report.name = "Toolbar edge test: " + control.rawValue
        report.lifetime = .keepAlways; add(report)
        chromeShot("Before native toolbar edge tap: " + control.rawValue)
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY)).tap()
    }

    /// A native keyboard can leave a zero-height AX object (and off-screen keys)
    /// after it visually closes. Only a positive-area keyboard in the current viewport
    /// can hide the download rows; never tap a retained off-screen keyboard key.
    private func visibleKeyboard() -> XCUIElement? {
        let viewport = app.frame
        return app.keyboards.allElementsBoundByIndex.first { keyboard in
            guard keyboard.exists else { return false }
            let visible = keyboard.frame.intersection(viewport)
            return !visible.isNull && !visible.isInfinite && !visible.isEmpty && visible.width > 1 && visible.height > 1
        }
    }

    /// Hide the actual visible keyboard once before testing a scrollable list or draft.
    private func hideKeyboard() {
        if let initial = visibleKeyboard() {
            // A keyboard can finish dismissing while we wait for its real system key.
            let key = initial.buttons["Hide keyboard"].firstMatch
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                self.visibleKeyboard() == nil || key.exists
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 25), .completed)
            if let keyboard = visibleKeyboard() {
                let keys = keyboard.buttons.matching(NSPredicate(format: "label == %@", "Hide keyboard"))
                let hide = keys.firstMatch
                XCTAssertEqual(keys.count, 1, "One actual visible keyboard Hide key")
                XCTAssertTrue(hide.exists && hide.isEnabled)
                let frame = hide.frame, keyboardFrame = keyboard.frame
                guard let window = app.windows.allElementsBoundByIndex.max(by: {
                    $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
                }) else { XCTFail("No content window for actual keyboard touch"); return }
                let viewport = window.frame
                XCTAssertFalse(frame.isEmpty || frame.isInfinite || frame.isNull)
                XCTAssertGreaterThanOrEqual(frame.width, 43.5)
                XCTAssertGreaterThanOrEqual(frame.height, 43.5)
                XCTAssertTrue(keyboardFrame.contains(frame) && viewport.contains(frame),
                              "Hide keyboard key is actually visible within the keyboard and viewport")
                let report = XCTAttachment(string: "Keyboard \(keyboardFrame); actual Hide keyboard key \(frame); AX hittable \(hide.isHittable)")
                report.name = "Actual keyboard key geometry"; report.lifetime = .keepAlways; add(report)
                chromeShot("Before actual Hide keyboard touch")
                window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
            }
        }
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.visibleKeyboard() == nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 25), .completed,
                       "No visible keyboard area may remain over the download list")
        if app.keyboards.firstMatch.exists {
            let report = XCTAttachment(string: "Keyboard AX objects remain, but none occupies visible area: \(app.keyboards.allElementsBoundByIndex.map(\.frame))")
            report.name = "Dismissed keyboard retains offscreen AX object"; report.lifetime = .keepAlways; add(report)
        }
        chromeShot("Download form or queue with no visible keyboard")
    }

    private func addConfirmation(_ count: Int, enabled: Bool = true) -> XCUIElement {
        // The visible confirm label changes from Download to a checkmark (Add 2); don't reuse
        // a dynamically replaced Any/firstMatch element captured before typing or deselecting.
        let label = count > 1 ? "Add \(count)" : "Download"
        let matches = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "downloads.add.confirm", label))
        let confirm = matches.firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 35), "Expected fresh confirm: \(label)")
        XCTAssertEqual(matches.count, 1)
        if enabled { actionable(confirm, timeout: 35) }
        else { XCTAssertFalse(confirm.isEnabled) }
        return confirm
    }

    /// Scroll only within the front list/form, never across an unrelated underlying browser page.
    private func reveal(_ target: XCUIElement, down: Bool = true) {
        for _ in 0..<6 {
            if target.exists && target.isHittable { return }
            let candidates = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
            guard let form = candidates.last(where: { $0.exists && $0.isHittable && $0.frame.height >= 180 }) else {
                XCTFail("No scroll container while looking for \(target)"); return
            }
            if down { form.swipeUp(velocity: .slow) } else { form.swipeDown(velocity: .slow) }
        }
        ready(target)
    }

    private func URLFor(_ name: String, slow: Bool = false) -> String {
        origin + "/dl/file?key=" + UUID().uuidString + "&name=" + name +
            // Only the active-control journey uses slow; 16 MiB at 64 KiB/s
            // leaves time for real pause/resume and details touches on a loaded runner.
            (slow ? "&size=16777216&slow=65536&ranges=0" : "&size=4097")
    }

    private func direct(_ name: String, slow: Bool = false) {
        let address = URLFor(name, slow: slow)
        let input = app.textFields["browser.downloadURL"].firstMatch
        tap(input)
        app.typeText(address)
        // Do not mistake the slow re-creation of the Paste/Download icon for an inaccessible
        // control. Require the complete actual typed address and then a fresh typed AX query.
        let typed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", address), object: input)
        XCTAssertEqual(XCTWaiter.wait(for: [typed], timeout: 35), .completed, "The full address must be entered")
        let matches = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                        "arrow.down.circle.fill", "Download Link"))
        let submit = matches.firstMatch
        XCTAssertTrue(submit.waitForExistence(timeout: 35), "Actual quick-download button must appear")
        XCTAssertEqual(matches.count, 1)
        XCTAssertTrue(submit.isEnabled)
        let frame = submit.frame
        guard let content = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window"); return }
        let viewport = content.frame
        XCTAssertFalse(frame.isEmpty || frame.isInfinite || frame.isNull)
        XCTAssertGreaterThanOrEqual(frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(frame.height, 43.5)
        XCTAssertTrue(viewport.contains(frame))
        XCTAssertTrue(frame.intersection(input.frame).isEmpty, "Download Link must not overlap the typed field")
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists { XCTAssertTrue(frame.intersection(keyboard.frame).isEmpty, "Keyboard must not cover Download Link") }
        if !submit.isHittable {
            let report = XCTAttachment(string: "Visible quick submit, AX says nonhittable: \(frame)\n" + submit.debugDescription)
            report.name = "Quick submit AX hit diagnostic"; report.lifetime = .keepAlways; add(report)
        }
        chromeShot("Before actual quick-download touch")
        // Exactly one real measured tap, no keyboard-submit fallback. Field clear and real
        // admitted row must result, otherwise this walk still fails.
        content.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let current = input.value as? String ?? ""
            return input.exists && (current.isEmpty || current == input.placeholderValue)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 35), .completed, "Quick submit must clear its address")
        if visibleKeyboard() != nil {
            chromeShot("Quick submit left keyboard visible")
        }
        hideKeyboard()
        // These journeys start with one new transfer. A stopped unnamed row is a real
        // failed admission, not a target hidden below the viewport. Wait for its actual
        // server filename or the observed terminal page error before trying any scroll.
        let named = matchingRow(name)
        let stopped = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "download.row",
            "No video was found on this page")).firstMatch
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            named.exists || stopped.exists
        }, object: nil)
        let result = XCTWaiter.wait(for: [arrived], timeout: 35)
        if stopped.exists || result != .completed || !named.exists {
            chromeShot("Quick download did not produce its server-named row")
            let report = XCTAttachment(string: app.debugDescription)
            report.name = "Actual failed quick download queue"; report.lifetime = .keepAlways; add(report)
            XCTFail("Expected \(name), found: \(app.descendants(matching: .any).matching(identifier: "download.row").allElementsBoundByIndex.map(\.label))")
            return
        }
        rowCount(1)
        // The first row is already materialized in this otherwise empty queue. If
        // inaccessible, fail its real hit-target check instead of swiping an AX
        // collection with no visible frame and obscuring a failed transfer.
        ready(named)
        chromeShot("Actual queued row after quick-download touch")
    }

    /// Use the native menu button, not its static 'Now' child. After software
    /// keyboard dismissal the sheet can move by 45pt. An absolute point computed
    /// from that child can land in the neighbouring row by the time it is sent.
    private func visibleStartControl(in form: XCUIElement, value: String) -> XCUIElement? {
        let matches = form.buttons.matching(NSPredicate(
            format: "label == %@ OR (label == %@ AND value == %@)", "Start, " + value, "Start", value))
        let button = matches.firstMatch
        guard button.exists, let snapshot = try? button.snapshot(),
              snapshot.isEnabled, matches.count == 1 else { return nil }
        let frame = snapshot.frame
        guard !frame.isNull, !frame.isEmpty, !frame.isInfinite,
              form.frame.insetBy(dx: -1, dy: -1).contains(frame), app.frame.contains(frame) else { return nil }
        return button
    }

    private func setStartHeld() {
        XCTAssertTrue(app.buttons["downloads.add.confirm"].firstMatch.exists ||
                      app.buttons["streamOptions.download"].firstMatch.exists,
                      "Start picker belongs to the open download draft or quality sheet")
        let forms = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
        guard let form = forms.filter({ $0.exists && $0.isHittable && $0.frame.height >= 180 }).max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No visible download form"); return }
        var start: XCUIElement?
        for step in 0...6 {
            if let found = visibleStartControl(in: form, value: "Now") { start = found; break }
            if step < 6 { form.swipeUp(velocity: .slow) }
        }
        guard let start else {
            let diagnostic = XCTAttachment(string: app.debugDescription)
            diagnostic.name = "Unresolved actual Start picker hierarchy"; diagnostic.lifetime = .keepAlways; add(diagnostic)
            chromeShot("Start picker not found")
            XCTFail("The visible Start row with the actual Now value must be identifiable"); return
        }
        chromeShot("Before real Start menu button")
        // Resolve the button-relative coordinate at dispatch, not from a saved
        // absolute frame or the text child. Require the actual menu after one tap.
        start.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let choices = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "When I Say So"))
        let timed = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "At a Time"))
        guard choices.firstMatch.waitForExistence(timeout: 25) else {
            chromeShot("After single real Start touch: menu missing")
            let report = XCTAttachment(string: app.debugDescription)
            report.name = "Start menu not presented after a single real tap"; report.lifetime = .keepAlways; add(report)
            XCTFail("Actual Start choices did not appear after one touch on the visible native button"); return
        }
        XCTAssertTrue(timed.firstMatch.waitForExistence(timeout: 15), "Start menu must show its scheduling choice too")
        XCTAssertTrue(timed.allElementsBoundByIndex.contains { !$0.frame.isEmpty && $0.isHittable })
        guard let choice = choices.allElementsBoundByIndex.first(where: { !$0.frame.isEmpty && $0.isHittable }) else {
            XCTFail("Actual visible When I Say So menu row is not available"); return
        }
        chromeShot("Actual Start menu")
        tap(choice, timeout: 25)
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.visibleStartControl(in: form, value: "When I Say So") != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 30), .completed,
                       "Actual Start row must display When I Say So before submission")
        chromeShot("Actual held selection in Start row")
    }

    private func draft(_ links: [String], keepKeyboard: Bool = false) {
        tap(ui("downloads.add"))
        let text = app.textFields["downloads.add.text"].firstMatch
        _ = addConfirmation(0, enabled: false)
        let header = app.navigationBars[QualityPanel.draft.rawValue].firstMatch
        guard header.exists, text.waitForExistence(timeout: 20),
              let field = try? text.snapshot(), field.isEnabled, field.elementType == .textField,
              app.textFields.matching(identifier: "downloads.add.text").count == 1 else {
            XCTFail("Expected one enabled address field on Add Downloads"); return
        }
        let frame = field.frame, bar = header.frame
        guard frame.width >= 44, frame.height >= 20, app.frame.contains(frame),
              frame.minY >= bar.maxY - 1, frame.minX >= bar.minX - 1, frame.maxX <= bar.maxX + 1 else {
            XCTFail("Draft address field clipped, offscreen or outside its sheet: \(frame) / \(bar)"); return
        }
        // An enabled, focused field was visible in the failed run, but repeated
        // independent hittability queries exhausted the timeout before any input.
        // Tap this measured field once and require *all* supplied URLs below.
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        text.typeText(links.joined(separator: " "))
        if !keepKeyboard { hideKeyboard() }
        let contents = app.textFields["downloads.add.text"].firstMatch.value as? String ?? ""
        for link in links { XCTAssertTrue(contents.contains(link), "The actual typed link is retained") }
        _ = addConfirmation(links.count)
    }

    private func checkPanel(_ confirm: XCUIElement, _ panel: QualityPanel) {
        XCTAssertEqual(confirm.identifier, panel.confirmID)
        _ = qualityHeader(panel)
    }

    private func setOrientation(_ value: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = value
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { [self] _, _ in
            let size = app.frame.size
            return value.isLandscape ? size.width > size.height : size.height > size.width
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 20), .completed, "Wait for new viewport")
    }

    func testDownloadToolbarAndDraftRemainClearInBothOrientations() {
        launch(); openDownloads()
        let add = ui("downloads.add"), options = ui("downloads.menu")
        for layout in [UIDeviceOrientation.landscapeLeft, .portrait] {
            setOrientation(layout)
            let addEnvelope = toolbarEnvelope(.add), optionsEnvelope = toolbarEnvelope(.options)
            XCTAssertTrue(addEnvelope.intersection(optionsEnvelope).isNull || addEnvelope.intersection(optionsEnvelope).isEmpty,
                          "Required 44pt toolbar touch areas must not overlap")
            separate(add, options)
            geometry(ui("browser.downloadURL"), minimum: 20)
            shoot("downloads toolbar \(layout.rawValue)")
            tapToolbarEdge(.add)
            let empty = addConfirmation(0, enabled: false)
            XCTAssertTrue(app.textFields["downloads.add.text"].firstMatch.waitForExistence(timeout: 20))
            chromeShot("Actual Add sheet after edge tap")
            touchQualityHeaderEdge(.draft, cancel: true)
            XCTAssertTrue(empty.waitForNonExistence(timeout: 15))
            ready(options)
            tapToolbarEdge(.options)
            XCTAssertTrue(button("Pause All").waitForExistence(timeout: 20), "The actual menu must open from the edge touch")
            chromeShot("Actual Download Options menu after edge tap")
            XCTAssertFalse(button("Pause All").isEnabled)
            XCTAssertFalse(button("Resume All").isEnabled)
            XCTAssertFalse(button("Clear Finished").isEnabled)
            let settings = button("Download Settings")
            geometry(settings, minimum: 32); tap(settings)
            let done = ui("panel.done")
            XCTAssertTrue(ui("downloads.ask").waitForExistence(timeout: 15))
            shoot("download settings open \(layout.rawValue)")
            // Like Add, UIKit reports the inner 36pt glass circle. Require a
            // real tap at the 44pt boundary to close this specific panel.
            tapToolbarEdge(.settingsDone)
            XCTAssertTrue(done.waitForNonExistence(timeout: 10))
            ready(add)
        }
        draft([URLFor("rotation-draft.bin")], keepKeyboard: true)
        XCTAssertNotNil(visibleKeyboard(), "Exercise rotation with the keyboard actually visible")
        checkPanel(addConfirmation(1), .draft)
        setOrientation(.landscapeLeft)
        let confirm = addConfirmation(1)
        checkPanel(confirm, .draft)
        XCTAssertTrue((ui("downloads.add.text").value as? String ?? "").contains("rotation-draft.bin"))
        shoot("draft keyboard and toolbar after rotation")
        touchQualityHeaderEdge(.draft, cancel: true)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        ready(options); rowCount(0)
    }

    func testDraftSelectionControlsAndHeldBatchReturnToUsableSelectionBar() {
        launch(); openDownloads()
        // A held batch has made no transfer request yet; its display names come from
        // the URL path, not from a query parameter used by the fixture's response header.
        let names = ["clip-1.mp4", "clip-2.mp4"]
        draft(names.map { origin + "/WorkspaceMedia/" + $0 })
        let toggle = app.buttons["downloads.add.selectAll"].firstMatch
        reveal(toggle); geometry(toggle, minimum: 43.5)
        XCTAssertEqual(toggle.label, "Select None")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
        _ = addConfirmation(0, enabled: false)
        geometry(toggle, minimum: 43.5); XCTAssertEqual(toggle.label, "Select All")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.94)).tap()
        _ = addConfirmation(2)
        setStartHeld()
        let commit = addConfirmation(2)
        checkPanel(commit, .draft); shoot("two selected held downloads before confirmation")
        touchQualityHeaderEdge(.draft, cancel: false); XCTAssertTrue(commit.waitForNonExistence(timeout: 10)); rowCount(2)
        for name in names {
            let rows = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@",
                                                         "download.row", name + ","))
            let row = rows.firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20), "Missing held row for " + name)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(row.value as? String, "Paused")
            XCTAssertTrue(row.label.contains("Paused"))
        }
        menu("Select…")
        let selectAll = button("Select All")
        geometry(selectAll, minimum: 32); tap(selectAll)
        _ = toolbarEnvelope(.selectionDone, in: "2 downloads")
        let resume = button("Resume"), pause = button("Pause"), remove = button("Remove"), more = button("More")
        for control in [resume, pause, remove, more] { geometry(control) }
        separate(resume, pause); separate(pause, more); separate(more, remove)
        shoot("selected downloads and bottom bar")
        tap(button("Select None"))
        XCTAssertFalse(resume.isEnabled); XCTAssertFalse(remove.isEnabled)
        // UIKit exposes the selected bar's 36pt painted checkmark. Exercise the
        // 44pt native slot itself; one physical edge tap must exit selection and keep both files.
        tapToolbarEdge(.selectionDone)
        XCTAssertTrue(ui("downloads.select.done").waitForNonExistence(timeout: 15))
        ready(app.navigationBars["Downloads"].buttons["downloads.menu"].firstMatch); rowCount(2)
        for name in names { XCTAssertEqual(matchingRow(name).value as? String, "Paused") }
        menu("Select…"); tap(button("Select All"))
        tap(button("Remove"))
        rowCount(0)
        XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.exists)
        ready(ui("downloads.add"))
    }

    private enum ActiveRowControl: String {
        case pause = "Pause", resume = "Resume"
        var symbol: String { self == .pause ? "pause.fill" : "play.fill" }
    }

    /// Read each control from a coherent XCTest snapshot. Looking up each field
    /// separately makes a full accessibility round trip for each changing byte count.
    private func transferNodes(_ snapshot: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
        var result: [any XCUIElementSnapshot] = [], pending: [any XCUIElementSnapshot] = [snapshot]
        while let node = pending.popLast() {
            result.append(node)
            pending.append(contentsOf: node.children)
        }
        return result
    }

    /// The row combines its accessibility children. Locate its own native action, not
    /// the separate overview Pause All or an unrelated global Button firstMatch.
    private func activeRowControl(_ row: XCUIElement, _ action: ActiveRowControl) -> CGRect? {
        let matches = row.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                       action.symbol, action.rawValue))
        guard matches.firstMatch.waitForExistence(timeout: 30), let snapshot = try? row.snapshot() else {
            XCTFail("Missing named row or its \(action.rawValue) control: \(row.debugDescription)")
            return nil
        }
        let controls = transferNodes(snapshot).filter {
            $0.elementType == .button && $0.identifier == action.symbol && $0.label == action.rawValue
        }
        guard controls.count == 1, let child = controls.first, child.isEnabled else {
            XCTFail("The named row must expose one enabled \(action.symbol) / \(action.rawValue): \(row.debugDescription)")
            return nil
        }
        let frame = child.frame, bounds = snapshot.frame, viewport = app.frame.insetBy(dx: -1, dy: -1)
        let report = XCTAttachment(string: "Row \(snapshot.label), \(bounds); \(child.label) \(frame)")
        report.name = "Measured named-row " + action.rawValue; report.lifetime = .keepAlways; add(report)
        chromeShot("Actual named-row " + action.rawValue + " target")
        XCTAssertFalse(frame.isEmpty || frame.isNull || frame.isInfinite)
        XCTAssertGreaterThanOrEqual(frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(frame.height, 43.5)
        XCTAssertTrue(bounds.contains(frame) && viewport.contains(frame),
                      "Actual row control must fit inside the named row and viewport")
        // The independent leading touch opens Details. Its entire 44pt area must
        // be in the row and disjoint from the real trailing pause/resume control.
        let detailsPoint = CGPoint(x: bounds.minX + 0.18 * bounds.width, y: bounds.minY + 0.48 * bounds.height)
        let details = CGRect(x: detailsPoint.x - 22, y: detailsPoint.y - 22, width: 44, height: 44)
        XCTAssertTrue(bounds.contains(details))
        XCTAssertTrue(details.intersection(frame).isNull || details.intersection(frame).isEmpty,
                      "Named row details and \(action.rawValue) hit areas overlap")
        return frame
    }

    private func touchActiveRowControl(_ row: XCUIElement, _ action: ActiveRowControl) {
        guard let frame = activeRowControl(row, action) else { return }
        guard let window = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window for actual row-control touch"); return }
        let viewport = window.frame
        XCTAssertTrue(viewport.contains(frame))
        // Exactly one actual touch at the exposed child's measured center, including
        // when XCTest reports a nonhittable child. No inferred trailing coordinates.
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let state = try? row.snapshot() else { return false }
            let next: ActiveRowControl = action == .pause ? .resume : .pause
            let controls = self.transferNodes(state).filter {
                $0.elementType == .button && $0.identifier == next.symbol && $0.label == next.rawValue && $0.isEnabled
            }
            return state.label.contains("Paused") == (action == .pause) && controls.count == 1
        }, object: nil)
        let result = XCTWaiter.wait(for: [changed], timeout: 35)
        chromeShot("Named row after actual " + action.rawValue + " touch")
        guard result == .completed else {
            XCTFail("The actual touch must change the same row to its opposite state: \(row.debugDescription)")
            return
        }
        rowCount(1)
    }

    /// Details uses distinct stable native button IDs. Never substitute the list's
    /// aggregate Pause All, the old row button, or a guessed painted-pill location.
    /// A measured physical touch and an opposite status/action in the same named
    /// Details headline are required even if XCTest misreports native hit arbitration.
    private func checkActiveDetailControl(_ name: String, _ action: ActiveRowControl, touch: Bool) {
        let id = action == .pause ? "download.details.pause" : "download.details.resume"
        let oppositeID = action == .pause ? "download.details.resume" : "download.details.pause"
        func activeStatus(_ node: any XCUIElementSnapshot) -> Bool {
            guard node.elementType == .staticText else { return false }
            return action == .pause
                ? node.label.range(of: #"^[0-9][0-9.,]*\s*(?:kB|KB|MB|B|bytes)\s+of\s+.*$"#,
                                   options: .regularExpression) != nil
                : node.label.hasPrefix("Paused")
        }
        var matched: (viewport: CGRect, nodes: [any XCUIElementSnapshot])?
        let deadline = Date().addingTimeInterval(35)
        repeat {
            if let tree = try? app.snapshot() {
                // The Application node need not have a frame. Use the actual
                // content window containing these controls, not a pinned overlay.
                let windows = tree.children.filter { $0.elementType == .window && !$0.frame.isEmpty }.map {
                    (viewport: $0.frame, nodes: transferNodes($0))
                }
                let candidates = windows.filter { window in
                    window.nodes.contains { $0.elementType == .button && $0.identifier == id } &&
                    window.nodes.contains(where: activeStatus)
                }
                if candidates.count == 1, !windows.contains(where: { window in
                    window.nodes.contains { $0.elementType == .button && $0.identifier == oppositeID }
                }) {
                    matched = candidates[0]; break
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        } while Date() < deadline
        guard let matched else {
            XCTFail("Missing actual \(id)/status in Details for \(name): \(app.debugDescription)"); return
        }
        let bars = matched.nodes.filter { $0.elementType == .navigationBar && $0.identifier == "Details" }
        let buttons = matched.nodes.filter { $0.elementType == .button && $0.identifier == id }
        guard bars.count == 1, let bar = bars.first, buttons.count == 1, let target = buttons.first,
              target.label == action.rawValue, target.isEnabled else {
            XCTFail("Expected one actual enabled \(id) in the front Details pane of \(name)"); return
        }
        let viewport = matched.viewport, navigation = bar.frame, frame = target.frame
        func usable(_ rect: CGRect) -> Bool {
            !rect.isEmpty && !rect.isNull && !rect.isInfinite &&
                rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
        }
        // Match both name and actual action to the visible Details pane. Neither
        // an offscreen accessibility object nor a background row may supply it.
        func inDetails(_ rect: CGRect) -> Bool {
            usable(rect) && viewport.insetBy(dx: -1, dy: -1).contains(rect) &&
                rect.minX >= navigation.minX - 1 && rect.maxX <= navigation.maxX + 1 &&
                rect.minY >= navigation.maxY - 1
        }
        let names = matched.nodes.filter { $0.elementType == .staticText && $0.label == name && inDetails($0.frame) }
        guard names.count == 1, let named = names.first?.frame else {
            XCTFail("Expected one visible filename in Details for \(name)"); return
        }
        XCTAssertTrue(usable(navigation) && inDetails(named))
        XCTAssertTrue(inDetails(frame) && frame.minY >= named.maxY - 1)
        XCTAssertGreaterThanOrEqual(frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(frame.height, 43.5)
        let visibleStatus = matched.nodes.filter { item in
            let f = item.frame
            return activeStatus(item) && inDetails(f) && f.minY >= named.maxY - 1 && f.maxY <= frame.minY + 1
        }
        XCTAssertEqual(visibleStatus.count, 1, "Expected the actual status above the uniquely identified Details button")
        let geometry = XCTAttachment(string: "Details \(navigation); name \(named); button \(frame); status \(visibleStatus.map(\.label))")
        geometry.name = "Measured Details " + action.rawValue + " button"
        geometry.lifetime = .keepAlways; add(geometry)
        chromeShot("Actual named Details " + action.rawValue + " state")
        if touch {
            let windows = app.windows.allElementsBoundByIndex.map { (element: $0, frame: $0.frame) }
            guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
                  window.frame == viewport else { XCTFail("Details changed window before the actual touch"); return }
            // One physical tap at the uniquely exposed button's measured center.
            // The next call must establish the opposite status and native action.
            window.element.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
        }
    }

    private func waitForNonzeroActiveProgress(_ row: XCUIElement) {
        // The real byte count and total in the row must change before testing an active transfer.
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let text = row.label
            // The native localized byte count can reach MB before the Mac returns its snapshot.
            // Require a nonzero received amount immediately before the total, not merely a size label.
            return text.range(of: #"[1-9][0-9.,]*\s*(?:kB|KB|MB|B|bytes)\s+of\s+"#, options: .regularExpression) != nil
                && !text.contains("Paused")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 40), .completed)
    }

    /// Historical selector name retained for the queue/Details Pause/Resume half.
    /// Cancellation is independently exercised by testActiveTransferCancelAndRemoveFromDetails.
    /// Both halves are required for the original combined journey's acceptance.
    func testActiveRowProgressPauseResumeAndCancelFromDetails() {
        launch(); openDownloads(); direct("progress-detail.bin", slow: true)
        let row = matchingRow("progress-detail.bin")
        ready(row)
        waitForNonzeroActiveProgress(row)
        // Exercise the actual row control and opposite state before navigating.
        touchActiveRowControl(row, .pause)
        touchActiveRowControl(row, .resume)
        guard activeRowControl(row, .pause) != nil else { return }
        // Tap its measured, disjoint leading area to open details rather than the trailing icon.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let back = app.navigationBars["Details"].buttons.firstMatch
        ready(back)
        XCTAssertTrue(app.staticTexts["progress-detail.bin"].firstMatch.waitForExistence(timeout: 15))
        checkActiveDetailControl("progress-detail.bin", .pause, touch: true)
        checkActiveDetailControl("progress-detail.bin", .resume, touch: true)
        checkActiveDetailControl("progress-detail.bin", .pause, touch: false)
        tap(back); ready(row)
        guard activeRowControl(row, .pause) != nil else { return }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        XCTAssertTrue(app.navigationBars["Details"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["progress-detail.bin"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["download.details.pause"].firstMatch.waitForExistence(timeout: 15))
        chromeShot("Resumed named transfer Details reentry")
    }

    /// The other half of the historical combined selector: use a new active
    /// transfer so a focused cancellation check does not repeat four proven
    /// Pause/Resume taps before it can reach the destructive action.
    func testActiveTransferCancelAndRemoveFromDetails() {
        let name = "cancel-detail.bin"
        launch(); openDownloads(); direct(name, slow: true)
        let row = matchingRow(name)
        ready(row)
        waitForNonzeroActiveProgress(row)
        guard activeRowControl(row, .pause) != nil else { return }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let bar = app.navigationBars["Details"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts[name].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["download.details.pause"].firstMatch.waitForExistence(timeout: 15))
        cancelActiveDetails(name, bar: bar)
    }

    private func cancelActiveDetails(_ name: String, bar: XCUIElement) {
        let panes = app.collectionViews.allElementsBoundByIndex.filter {
            $0.staticTexts[name].firstMatch.exists
        }
        guard panes.count == 1, let list = panes.first,
              let window = app.windows.allElementsBoundByIndex.max(by: {
                  $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
              }) else {
            XCTFail("Expected a unique Details collection containing \(name) and a content window")
            return
        }
        let matches = app.buttons.matching(identifier: "download.remove")
        let remove = matches.firstMatch

        func usable(_ rect: CGRect) -> Bool {
            !rect.isEmpty && !rect.isNull && !rect.isInfinite &&
                rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
        }

        func revealAndTouchRemove() -> Bool {
            for step in 0...5 {
                guard bar.exists, list.exists else {
                    XCTFail("The named Details list unexpectedly disappeared"); return false
                }
                let viewport = window.frame, navigation = bar.frame, collection = list.frame
                let clip = collection.intersection(viewport)
                guard usable(navigation), usable(clip),
                      clip.minX >= navigation.minX - 1 && clip.maxX <= navigation.maxX + 1,
                      clip.maxY > navigation.maxY else {
                    XCTFail("The measured Details list no longer fits its own navigation pane"); return false
                }
                // Do not begin a drag in the toolbar or outside the clipped list.
                let body = CGRect(x: clip.minX, y: max(clip.minY, navigation.maxY),
                                  width: clip.width, height: clip.maxY - max(clip.minY, navigation.maxY))
                guard body.height >= 180 else { XCTFail("Details has no scrollable viewport"); return false }
                func coordinate(_ point: CGPoint) -> XCUICoordinate {
                    window.coordinate(withNormalizedOffset: .zero)
                        .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY))
                }
                if remove.exists {
                    guard matches.count == 1, remove.label == "Cancel and Delete Partial Data", remove.isEnabled else {
                        XCTFail("Expected the unique active-transfer partial-data removal button, not the finished-file action")
                        return false
                    }
                    let frame = remove.frame
                    if usable(frame) && body.contains(frame) {
                        XCTAssertGreaterThanOrEqual(frame.width, 40)
                        XCTAssertGreaterThanOrEqual(frame.height, 40)
                        let report = XCTAttachment(string: "Details \(name); collection \(collection); visible body \(body); actual removal \(frame); AX hittable \(remove.isHittable)\n" + app.debugDescription)
                        report.name = "Measured active Details removal"; report.lifetime = .keepAlways; add(report)
                        chromeShot("Before actual Cancel and Delete Partial Data touch")
                        coordinate(CGPoint(x: frame.midX, y: frame.midY)).tap()
                        return true
                    }
                }
                if step == 5 { break }
                // XCTest previously declared this exact visible collection's swipe
                // frame empty. Use an ordinary finger drag within the independently
                // measured, unobstructed collection/body, not the collection's hit
                // point arbitration, guessed screen coordinates or a hidden action.
                let from = CGPoint(x: body.midX, y: body.maxY - 30)
                let to = CGPoint(x: body.midX, y: body.minY + 30)
                XCTAssertTrue(body.contains(from) && body.contains(to))
                chromeShot("Before measured Details scroll \(step + 1)")
                coordinate(from).press(forDuration: 0.05, thenDragTo: coordinate(to),
                                       withVelocity: .slow, thenHoldForDuration: 0)
                chromeShot("After actual Details scroll \(step + 1)")
            }
            let report = XCTAttachment(string: app.debugDescription)
            report.name = "Unresolved active Details removal"; report.lifetime = .keepAlways; add(report)
            XCTFail("The actual partial-data removal button never became visible")
            return false
        }

        guard revealAndTouchRemove() else { return }
        let alert = app.alerts.firstMatch
        func confirmUnfinishedQuestion() {
            XCTAssertTrue(alert.waitForExistence(timeout: 8))
            XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "unfinished file")).firstMatch.exists,
                          "The real removal question must explicitly describe the unfinished data")
            XCTAssertTrue(alert.buttons["Cancel"].exists && alert.buttons["Remove"].exists)
            chromeShot("Actual unfinished download removal question")
        }
        confirmUnfinishedQuestion()
        tap(alert.buttons["Cancel"])
        XCTAssertTrue(alert.waitForNonExistence(timeout: 15))
        XCTAssertTrue(bar.exists, "Declining must keep this Details pane open")
        guard revealAndTouchRemove() else { return }
        confirmUnfinishedQuestion()
        tap(alert.buttons["Remove"])
        rowCount(0)
        XCTAssertFalse(matchingRow(name).exists)
        ready(ui("downloads.menu"))
        chromeShot("Actual active download removed from the queue")
    }

    func testCompletedDetailsContextActionsAndDeleteTooConfirmation() {
        launch(); openDownloads(); direct("trash-confirm.bin")
        let row = matchingRow("trash-confirm.bin")
        actionable(button("Open"), timeout: 40)
        geometry(button("Open"))
        row.press(forDuration: 1.05)
        geometry(button("Details"), minimum: 32); tap(button("Details"))
        let back = app.navigationBars["Details"].buttons.firstMatch
        ready(back); geometry(button("Open")); geometry(button("Show in Folder"))
        separate(button("Open"), button("Show in Folder")); shoot("completed download details")
        tap(back); ready(row)
        menu("Clear Finished")
        let alert = app.alerts.firstMatch, keep = alert.buttons["Keep File"], discard = alert.buttons["Delete File Too"]
        ready(keep); ready(discard); separate(keep, discard)
        shoot("choice between keeping and trashing a finished file")
        tap(discard)
        rowCount(0); XCTAssertTrue(app.staticTexts["No Downloads Yet"].firstMatch.exists)
        ready(ui("downloads.menu"))
    }

    private enum DownloadSettingSwitch: String, CaseIterable, Hashable {
        case ask = "downloads.ask"
        case organize = "downloads.organize"
        case limit = "downloads.limited"
    }

    private func settingSwitch(_ id: DownloadSettingSwitch) -> XCUIElement { app.switches[id.rawValue].firstMatch }

    private func expectSettingSwitch(_ id: DownloadSettingSwitch, _ expected: String) {
        let row = settingSwitch(id)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 25), .completed, "Native switch \(id.rawValue) must be \(expected)")
    }

    /// XCTest's hit point for the combined native Switch can be the center of its full-width
    /// label row. Touch the actual trailing mechanism, not the label. Keep the binary-value
    /// change and neighboring switch assertions mandatory; no alternate tap or retry.
    @discardableResult private func flipSettingSwitch(_ id: DownloadSettingSwitch) throws -> String {
        let row = settingSwitch(id)
        reveal(row); geometry(row)
        XCTAssertTrue(row.isEnabled)
        let old = try XCTUnwrap(row.value as? String)
        XCTAssertTrue(["0", "1"].contains(old))
        let expected = old == "1" ? "0" : "1"
        let rowFrame = row.frame
        var neighbors = [DownloadSettingSwitch: String]()
        for other in DownloadSettingSwitch.allCases where other != id {
            let peer = settingSwitch(other)
            if peer.exists && peer.isHittable {
                separate(row, peer)
                let value = try XCTUnwrap(peer.value as? String)
                XCTAssertTrue(["0", "1"].contains(value))
                neighbors[other] = value
            }
        }

        let native = row.descendants(matching: .switch).firstMatch
        let track: CGRect
        if native.exists {
            track = native.frame
            XCTAssertTrue(native.isEnabled)
            XCTAssertEqual(native.value as? String, old, "Mechanism and row must agree")
            XCTAssertLessThan(track.width, rowFrame.width)
        } else if rowFrame.width < 90 {
            // A platform that exposes the track itself directly as the identifier's Switch.
            track = rowFrame
        } else {
            // The combined iPad row exposes just one AX Switch. Its trailing native track
            // is 63 x 28 pt in the captured settings sheet, not the center of the long row.
            track = CGRect(x: rowFrame.maxX - 63, y: rowFrame.midY - 14, width: 63, height: 28)
            XCTAssertGreaterThan(track.midX, rowFrame.midX, "Actual visible mechanism is at the trailing edge")
        }
        XCTAssertFalse(track.isEmpty || track.isInfinite || track.isNull)
        XCTAssertTrue(rowFrame.contains(track), "Mechanism outside its labeled row")
        guard let window = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No settings content window"); return expected }
        let viewport = window.frame
        XCTAssertTrue(viewport.contains(track))
        let report = XCTAttachment(string: "Native switch \(id.rawValue): row \(rowFrame), control \(track); \(old) -> \(expected)")
        report.name = "Native switch measured touch"; report.lifetime = .keepAlways; add(report)
        chromeShot("Before actual switch touch: " + id.rawValue)
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: track.midX - viewport.minX, dy: track.midY - viewport.minY)).tap()
        expectSettingSwitch(id, expected)
        for (other, value) in neighbors { expectSettingSwitch(other, value) }
        chromeShot("After actual switch touch: " + id.rawValue)
        return expected
    }

    func testDownloadSettingSwitchesRevealTheirDependentsAndPersistAcrossSheetReopening() throws {
        launch(); openDownloads(); menu("Download Settings")
        let ask = settingSwitch(.ask), organize = settingSwitch(.organize), limit = settingSwitch(.limit)
        ready(ask); ready(organize)
        let a = try XCTUnwrap(ask.value as? String), b = try XCTUnwrap(organize.value as? String)
        XCTAssertTrue(["0", "1"].contains(a)); XCTAssertTrue(["0", "1"].contains(b))
        geometry(ask); geometry(organize); separate(ask, organize)
        let newAsk = try flipSettingSwitch(.ask)
        XCTAssertEqual(newAsk, a == "1" ? "0" : "1")
        expectSettingSwitch(.organize, b)
        let newOrganize = try flipSettingSwitch(.organize)
        XCTAssertEqual(newOrganize, b == "1" ? "0" : "1")
        expectSettingSwitch(.ask, newAsk)

        reveal(limit); geometry(limit)
        let initialLimit = try XCTUnwrap(limit.value as? String)
        XCTAssertTrue(["0", "1"].contains(initialLimit))
        if initialLimit == "0" {
            let enabledLimit = try flipSettingSwitch(.limit)
            XCTAssertEqual(enabledLimit, "1")
        }
        let speed = ui("downloads.speed")
        reveal(speed); ready(speed)
        shoot("revealed global speed control")
        tap(ui("panel.done")); ready(ui("downloads.menu"))
        menu("Download Settings")
        ready(settingSwitch(.ask)); expectSettingSwitch(.ask, newAsk)
        ready(settingSwitch(.organize)); expectSettingSwitch(.organize, newOrganize)
        reveal(settingSwitch(.limit)); expectSettingSwitch(.limit, "1")
        let disabledLimit = try flipSettingSwitch(.limit)
        XCTAssertEqual(disabledLimit, "0")
        XCTAssertTrue(speed.waitForNonExistence(timeout: 12))
        tap(ui("panel.done")); ready(ui("downloads.menu"))

        // Turning off the dependent speed control must persist without changing its neighbors.
        menu("Download Settings")
        ready(settingSwitch(.ask)); expectSettingSwitch(.ask, newAsk)
        ready(settingSwitch(.organize)); expectSettingSwitch(.organize, newOrganize)
        reveal(settingSwitch(.limit)); expectSettingSwitch(.limit, "0")
        XCTAssertFalse(ui("downloads.speed").exists)
        tap(ui("panel.done")); ready(ui("downloads.menu")); rowCount(0)
    }

    func testHeldDetailsRenameAndScheduledStartNowPreserveTheSameRow() {
        launch(); openDownloads(); draft([URLFor("held-before.bin")])
        setStartHeld()
        tap(ui("downloads.add.confirm")); rowCount(1)
        let original = matchingRow("held-before.bin"), renamed = matchingRow("held-after.bin")
        ready(original); XCTAssertTrue(original.label.contains("Paused"))
        original.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.48)).tap()
        let details = app.navigationBars["Details"], more = details.buttons["More"].firstMatch
        ready(details)
        // Require the native hit extension outside the painted More icon to
        // open its real menu before Rename can be reached.
        tapToolbarEdge(.heldDetailsMore); tap(button("Rename…"))
        let field = app.textFields["Name"].firstMatch, accept = ui("download.rename.confirm")
        ready(field); XCTAssertFalse(accept.isEnabled)
        let before = field.value as? String ?? ""
        tap(field); field.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: before.count))
        field.typeText("held-after.bin"); actionable(accept); checkPanel(accept, .rename)
        shoot("rename download sheet")
        touchQualityHeaderEdge(.rename, cancel: false); XCTAssertTrue(accept.waitForNonExistence(timeout: 10))
        ready(more); XCTAssertTrue(app.staticTexts["held-after.bin"].firstMatch.exists)
        tap(more); tap(button("Start Later…"))
        let set = ui("download.startLater.confirm")
        actionable(set); checkPanel(set, .schedule); shoot("schedule download sheet")
        touchQualityHeaderEdge(.schedule, cancel: false); XCTAssertTrue(set.waitForNonExistence(timeout: 10))
        tap(details.buttons.firstMatch)
        XCTAssertTrue(original.waitForNonExistence(timeout: 10))
        ready(renamed); rowCount(1); geometry(button("Start Now"))
        tap(button("Start Now"))
        actionable(button("Open"), timeout: 50)
        ready(renamed); rowCount(1); shoot("renamed and completed after Start Now")
    }

    // A native Picker inside a Menu is shown as a submenu named Show. UIKit may
    // omit the SwiftUI identifier on that native row. Scope the lookup to exact
    // native menu labels/selected value, and establish the actual menu before tapping.
    private func chooseDownloadFilter(from current: String, to wanted: String) {
        func predicate(_ labels: [String], id: String? = nil) -> NSPredicate {
            var alternatives = labels.map { NSPredicate(format: "label == %@", $0) }
            if let id { alternatives.append(NSPredicate(format: "identifier == %@", id)) }
            return NSCompoundPredicate(orPredicateWithSubpredicates: alternatives)
        }
        func exactRows(_ labels: [String], id: String? = nil) -> [XCUIElement] {
            let match = predicate(labels, id: id)
            return app.buttons.matching(match).allElementsBoundByIndex
                + app.descendants(matching: .menuItem).matching(match).allElementsBoundByIndex
        }
        func capture(_ title: String) {
            chromeShot(title)
            let report = XCTAttachment(string: app.debugDescription)
            report.name = title + " - actual hierarchy"; report.lifetime = .keepAlways; add(report)
        }
        func checkMenuGeometry(_ rows: [XCUIElement]) {
            let viewport = app.frame.insetBy(dx: -1, dy: -1)
            let frames = rows.map(\.frame)
            for frame in frames {
                XCTAssertFalse(frame.isEmpty || frame.isNull || frame.isInfinite)
                XCTAssertGreaterThanOrEqual(frame.width, 32)
                XCTAssertGreaterThanOrEqual(frame.height, 32,
                                            "Native menu row must have its visible control area")
                XCTAssertTrue(viewport.contains(frame))
            }
            for (index, frame) in frames.enumerated() {
                for peer in frames.dropFirst(index + 1) {
                    let overlap = frame.intersection(peer)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1,
                                  "Competing native menu rows overlap: \(frame), \(peer)")
                }
            }
        }

        tap(ui("downloads.menu"))
        let menu = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !exactRows(["Download Settings"]).isEmpty && !exactRows(["Pause All"]).isEmpty
        }, object: nil)
        let opened = XCTWaiter.wait(for: [menu], timeout: 35)
        capture("Actual Download Options for filter " + current)
        guard opened == .completed else {
            XCTFail("The real Options tap did not reveal the native Download Options menu"); return
        }
        // The actual visible submenu label is Show. Native accessibility may append its
        // selected value (but not any guessed or substring-matched control).
        let showRows = exactRows(["Show", "Show, " + current], id: "downloads.filter")
        let kindRows = exactRows(["Kind", "Kind, Every Kind"])
        let sortRows = exactRows(["Sort Finished", "Sort Finished, Newest First"])
        let settingsRows = exactRows(["Download Settings"])
        let pauseRows = exactRows(["Pause All"])
        guard showRows.count == 1, kindRows.count == 1, sortRows.count == 1,
              settingsRows.count == 1, pauseRows.count == 1 else {
            XCTFail("Expected unique Show, Kind, Sort Finished, Download Settings and Pause All menu rows"); return
        }
        let show = showRows[0]
        checkMenuGeometry([show, kindRows[0], sortRows[0], settingsRows[0], pauseRows[0]])
        tap(show, timeout: 30)

        let choices = ["All", "Active", "Finished", "Problems"]
        XCTAssertTrue(choices.contains(wanted))
        let submenu = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !exactRows(["Problems"]).isEmpty && !exactRows(["Active"]).isEmpty
        }, object: nil)
        let shown = XCTWaiter.wait(for: [submenu], timeout: 35)
        capture("Actual Show submenu from " + current)
        guard shown == .completed else {
            XCTFail("The real Show touch did not reveal the native filter choices"); return
        }
        let rows = choices.map { exactRows([$0]) }
        guard rows.allSatisfy({ $0.count == 1 }), let index = choices.firstIndex(of: wanted) else {
            XCTFail("Expected exactly one native menu row for each of All, Active, Finished and Problems"); return
        }
        checkMenuGeometry(rows.map { $0[0] })
        tap(rows[index][0], timeout: 30)
    }

    func testDownloadSearchFiltersAndEmptyChoiceReturnToOriginalQueue() {
        launch(); openDownloads()
        direct("filter-finished.bin")
        actionable(button("Open"), timeout: 40)
        draft([URLFor("filter-held.bin")]); setStartHeld(); tap(ui("downloads.add.confirm")); rowCount(2)
        let readyRow = matchingRow("filter-finished.bin"), held = matchingRow("filter-held.bin")
        let named = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            readyRow.exists && held.exists
        }, object: nil)
        let settled = XCTWaiter.wait(for: [named], timeout: 25)
        chromeShot("Actual finished and held source rows before filtering")
        let report = XCTAttachment(string: app.debugDescription)
        report.name = "Two original download rows"; report.lifetime = .keepAlways; add(report)
        XCTAssertEqual(settled, .completed)
        XCTAssertTrue(readyRow.label.contains("in Downloads"), "The named first row must actually be saved")
        XCTAssertTrue(held.label.contains("Paused"), "The second named row must really be held")
        chooseDownloadFilter(from: "All", to: "Finished")
        rowCount(1); XCTAssertTrue(readyRow.exists); XCTAssertFalse(held.exists)
        chooseDownloadFilter(from: "Finished", to: "Problems")
        rowCount(0)
        tap(button("Show All")); rowCount(2)
        XCTAssertTrue(readyRow.exists); XCTAssertTrue(held.exists)
        let search = app.searchFields.firstMatch
        ready(search); tap(search); search.typeText("filter-held")
        rowCount(1); XCTAssertTrue(held.exists); XCTAssertFalse(readyRow.exists)
        shoot("download name search")
        search.typeText("-missing")
        rowCount(0)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "No Results")).firstMatch.waitForExistence(timeout: 8))
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "filter-held-missing".count))
        rowCount(2); XCTAssertTrue(readyRow.exists); XCTAssertTrue(held.exists)
    }

    /// One actual Advanced result in the local Separate sound fixture. The
    /// detector's generic Any query previously passed actionability, then lost
    /// hit arbitration while the native result was visibly present.
    private func touchAdvancedFixtureVideo() {
        let bar = app.navigationBars["Advanced Detection"].firstMatch
        let videos = app.buttons.matching(identifier: "detection.video")
        let video = videos.firstMatch
        let found = video.waitForExistence(timeout: 60)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "Exact Advanced Detection fixture result"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        chromeShot("Actual Advanced detector result")
        guard found, bar.exists, videos.count == 1, video.isEnabled else {
            XCTFail("Expected one enabled native detection.video in the Advanced Detection sheet"); return
        }
        let titleParts = video.label.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        XCTAssertTrue(titleParts.contains("Separate sound") ||
                      video.staticTexts["Separate sound"].firstMatch.exists,
                      "The native result must be the exact local Separate sound video")
        guard let window = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window for the Advanced result"); return }
        let viewport = window.frame, navigation = bar.frame, frame = video.frame
        func usable(_ rect: CGRect) -> Bool {
            !rect.isEmpty && !rect.isNull && !rect.isInfinite &&
                rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
        }
        let forms = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex
        let owning = forms.filter { form in
            let bounds = form.frame
            return form.exists && usable(bounds) && bounds.contains(frame) &&
                form.buttons.matching(identifier: "detection.video").count == 1
        }
        guard owning.count == 1, usable(navigation), usable(frame),
              viewport.insetBy(dx: -1, dy: -1).contains(frame),
              frame.minX >= navigation.minX - 1, frame.maxX <= navigation.maxX + 1,
              frame.minY >= navigation.maxY - 1, frame.width >= 40, frame.height >= 40 else {
            XCTFail("Actual Advanced result is not fully visible inside its own sheet: \(frame)"); return
        }
        let report = XCTAttachment(string: "Advanced Detection \(navigation); actual native result \(frame); title \(video.label); AX hittable \(video.isHittable)")
        report.name = "Measured Advanced fixture video button"; report.lifetime = .keepAlways; add(report)
        // One ordinary tap at the uniquely exposed native result's own center,
        // never a coordinate inferred from its historical screenshot.
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - viewport.minX, dy: frame.midY - viewport.minY)).tap()
    }

    /// The fourth stream row can leave the Advanced action partially clipped at
    /// the popover's lower edge even when its AX element exists. Scroll the list
    /// that owns it, not the fixed navigation title or the web page underneath.
    private func touchAdvancedEntry() {
        let bar = app.navigationBars["Detected Media"].firstMatch
        guard bar.waitForExistence(timeout: 25),
              let window = app.windows.allElementsBoundByIndex.max(by: {
                  $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
              }) else { XCTFail("No front Detected Media panel on the content window"); return }
        let viewport = window.frame, header = bar.frame
        let lists = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex
        let owners = lists.filter { list in
            let bounds = list.frame
            guard bounds.width >= 180, bounds.height >= 160, bounds.minX >= header.minX - 2,
                  bounds.maxX <= header.maxX + 2, viewport.insetBy(dx: -1, dy: -1).contains(bounds) else { return false }
            return list.buttons.matching(identifier: "browser.media.download").count > 0 ||
                   list.buttons.matching(identifier: "browser.media.advanced").count > 0
        }
        guard owners.count == 1, let owner = owners.first else {
            XCTFail("Expected a unique Detected Media list holding the real stream or Advanced rows"); return
        }
        func screenPoint(_ p: CGPoint) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: p.x - viewport.minX, dy: p.y - viewport.minY))
        }
        for attempt in 0...3 {
            guard let list = try? owner.snapshot() else { XCTFail("Could not snapshot Detected Media"); return }
            let top = max(list.frame.minY, header.maxY) + 4
            let usable = CGRect(x: list.frame.minX, y: top, width: list.frame.width,
                                height: max(0, list.frame.maxY - top - 6))
            guard usable.height >= 150 else { XCTFail("Detected Media list is occluded"); return }
            let matches = transferNodes(list).filter { $0.elementType == .button && $0.identifier == "browser.media.advanced" }
            guard matches.count <= 1 else { XCTFail("Ambiguous Advanced Detection row"); return }
            if let row = matches.first, usable.contains(row.frame) {
                let labels = row.label.components(separatedBy: CharacterSet(charactersIn: ",\n"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard row.isEnabled, row.frame.height >= 43.5, row.frame.width >= 43.5,
                      labels.contains("Advanced Detection") || transferNodes(row).contains(where: {
                          $0.elementType == .staticText && $0.label == "Advanced Detection"
                      }) else { XCTFail("Advanced Detection must be a visible, enabled, full-size named action"); return }
                chromeShot("Fully visible Advanced Detection action before its single touch")
                screenPoint(CGPoint(x: row.frame.midX, y: row.frame.midY)).tap()
                XCTAssertTrue(app.navigationBars["Advanced Detection"].firstMatch.waitForExistence(timeout: 35),
                              "The actual Advanced Detection action must present its own sheet on one touch")
                return
            }
            if attempt < 3 {
                let searchAbove = matches.first.map { !$0.frame.isEmpty && $0.frame.midY < usable.minY } ?? false
                let high = CGPoint(x: usable.midX, y: usable.minY + 0.24 * usable.height)
                let low = CGPoint(x: usable.midX, y: usable.minY + 0.73 * usable.height)
                screenPoint(searchAbove ? high : low).press(forDuration: 0.13, thenDragTo: screenPoint(searchAbove ? low : high))
            }
        }
        chromeShot("Advanced Detection action still outside the front list")
        XCTFail("Advanced Detection was not fully revealed by scrolling its own list")
    }

    private func openQuality(advanced: Bool) {
        launch(advanced ? "/detect/stream.html" : "/browser-media/page")
        touchBrowserEntry(.detectedMedia)
        XCTAssertTrue(app.staticTexts["Detected Media"].firstMatch.waitForExistence(timeout: 20),
                      "Touch must actually open the detected media panel")
        chromeShot("After measured touch: detected media panel")
        if advanced {
            touchAdvancedEntry()
            touchAdvancedFixtureVideo()
        } else {
            let native = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "browser.media.download", "Choose quality and download")).firstMatch
            actionable(native, timeout: 30); geometry(native); shoot("native detected stream")
            tap(native)
        }
        actionable(ui("streamOptions.download"), timeout: 40)
        if advanced {
            XCTAssertTrue(app.navigationBars["Download Video"].firstMatch.waitForExistence(timeout: 20))
            let names = app.textFields.matching(identifier: "streamOptions.name")
            let field = names.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 20))
            XCTAssertEqual(names.count, 1)
            XCTAssertEqual(field.value as? String, "Separate sound",
                           "The actual Advanced result touch must open its own quality sheet")
            chromeShot("Advanced Separate sound quality after actual result touch")
        }
    }

    private enum QualityPanel: String {
        case quality = "Download Video"
        case destination = "Choose a Folder"
        case draft = "Add Downloads"
        case rename = "Rename"
        case schedule = "Start Later"

        var confirmID: String {
            switch self {
            case .quality: return "streamOptions.download"
            case .destination: return "destination.confirm"
            case .draft: return "downloads.add.confirm"
            case .rename: return "download.rename.confirm"
            case .schedule: return "download.startLater.confirm"
            }
        }
    }

    /// These two real PanelSheet headers use native navigation-bar glass. The 36pt
    /// painted AX rectangle observed in the runner is not enough to establish a 44pt
    /// hit area: measure both envelopes and actually exercise the edge that lies
    /// beyond that painted rectangle when closing the nested picker or submitting.
    private func qualityHeader(_ panel: QualityPanel) -> (cancel: CGRect, confirm: CGRect) {
        let bar = app.navigationBars[panel.rawValue].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 20), "Actual active \(panel.rawValue) bar")
        let window = app.frame
        func envelope(_ id: String) -> CGRect {
            let matches = bar.buttons.matching(identifier: id)
            let control = matches.firstMatch
            XCTAssertTrue(control.waitForExistence(timeout: 20))
            XCTAssertEqual(matches.count, 1, "Exactly one \(id) in the active \(panel.rawValue) header")
            // A destination confirm can be disabled when nothing is selected; its
            // actual bounds still need to be visible and clear of the cancel.
            let f = control.frame
            XCTAssertFalse(f.isEmpty || f.isNull || f.isInfinite)
            // Marked PanelAction buttons expose the checkmark rather than the
            // whole toolbar slot. Non-glyph labels retain the measured 36pt
            // painted minimum. The 44pt areas must fit without overlap; the
            // actual enabled controls are exercised at the edge below.
            let symbol = id == panel.confirmID && (
                (panel == .destination && control.label == "Choose") ||
                (panel == .draft && control.label == "Add 2") ||
                (panel == .rename && control.label == "Rename") ||
                (panel == .schedule && control.label == "Set"))
            if panel == .destination && id == panel.confirmID {
                XCTAssertFalse(control.isEnabled, "No folder has been selected in this Cancel round trip")
            }
            XCTAssertGreaterThanOrEqual(f.width, symbol ? 27.5 : 35.5)
            XCTAssertGreaterThanOrEqual(f.height, symbol ? 27.5 : 35.5)
            let width = max(44, f.width), height = max(44, f.height)
            let touch = CGRect(x: f.midX - width / 2, y: f.midY - height / 2, width: width, height: height)
            XCTAssertTrue(bar.frame.insetBy(dx: -1, dy: -1).contains(touch), "44pt touch envelope must fit its own navigation bar")
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(touch), "44pt touch envelope must remain on-screen")
            return touch
        }
        let cancel = envelope("panel.cancel"), confirm = envelope(panel.confirmID)
        XCTAssertTrue(cancel.intersection(confirm).isEmpty, "Cancel and confirming 44pt touch areas must not overlap")
        let report = XCTAttachment(string: "Active header \(panel.rawValue): cancel envelope \(cancel); confirm envelope \(confirm)")
        report.name = "Native 44pt panel geometry"; report.lifetime = .keepAlways; add(report)
        chromeShot("Measured actual \(panel.rawValue) header")
        return (cancel, confirm)
    }

    private func touchQualityHeaderEdge(_ panel: QualityPanel, cancel: Bool) {
        let areas = qualityHeader(panel), area = cancel ? areas.cancel : areas.confirm
        let id = cancel ? "panel.cancel" : panel.confirmID
        let control = app.navigationBars[panel.rawValue].buttons[id].firstMatch
        XCTAssertTrue(control.exists && control.isEnabled)
        let frame = control.frame
        // For a narrow marked icon prove the *horizontal* extension beyond
        // its AX glyph; otherwise exercise the bottom of the native toolbar slot.
        let point = frame.width < 35.5 ? CGPoint(x: area.maxX - 1, y: area.midY) :
            CGPoint(x: area.midX, y: area.maxY - 1)
        XCTAssertTrue(area.contains(point))
        if frame.height < 42 { XCTAssertFalse(frame.contains(point), "Exercise the genuine extension beyond painted AX bounds") }
        guard let window = app.windows.allElementsBoundByIndex.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No content window for measured panel touch"); return }
        let viewport = window.frame
        XCTAssertTrue(viewport.contains(point))
        let report = XCTAttachment(string: "Actual \(panel.rawValue) \(id) edge touch \(point); painted AX \(frame); 44pt target \(area)")
        report.name = "Native panel edge touch"; report.lifetime = .keepAlways; add(report)
        chromeShot("Before actual \(panel.rawValue) edge touch")
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).tap()
    }

    private func visibleQualityChoices() -> Set<String> {
        let qualityBar = app.navigationBars[QualityPanel.quality.rawValue].firstMatch
        XCTAssertTrue(qualityBar.exists)
        let forms = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex
        guard let form = forms.filter({ $0.exists && $0.isHittable }).max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
        }) else { XCTFail("No actual quality choices form"); return [] }
        // choiceRow uses isSelected; capture the row's leading title rather than a changing
        // estimated byte count in its combined accessibility label.
        let selected = form.buttons.allElementsBoundByIndex.filter { row in
            row.exists && row.isSelected && !row.frame.isEmpty && form.frame.contains(row.frame)
        }
        let titles = Set(selected.map { row in
            let leading = row.staticTexts.firstMatch
            if leading.exists { return leading.label }
            return row.label.components(separatedBy: CharacterSet(charactersIn: ",\n")).first ?? row.label
        })
        let qualityHeading = form.staticTexts["Quality"].firstMatch
        if qualityHeading.exists && form.frame.contains(qualityHeading.frame) {
            XCTAssertFalse(titles.isEmpty, "Visible quality choices must have a selected row")
        }
        return titles
    }

    /// Native's actual Download Video Name is a TextField in the front CardList.
    /// Its rendered frame can be visible while a generic Any/firstMatch query
    /// loses XCTest hit arbitration. Resolve that precise native field instead.
    private func measuredNativeQualityName() -> (field: XCUIElement, window: XCUIElement, frame: CGRect)? {
        let bar = app.navigationBars[QualityPanel.quality.rawValue].firstMatch
        let fields = app.textFields.matching(identifier: "streamOptions.name")
        let field = fields.firstMatch
        func usable(_ frame: CGRect) -> Bool {
            !frame.isEmpty && !frame.isNull && !frame.isInfinite &&
                frame.minX.isFinite && frame.minY.isFinite && frame.maxX.isFinite && frame.maxY.isFinite
        }
        func diagnostic(_ message: String) {
            let report = XCTAttachment(string: message + "\n" + app.debugDescription)
            report.name = "Unresolved Native quality Name"; report.lifetime = .keepAlways; add(report)
            chromeShot("Native quality Name not verified")
            XCTFail(message)
        }
        guard bar.exists, !app.navigationBars[QualityPanel.destination.rawValue].firstMatch.exists,
              field.waitForExistence(timeout: 20), fields.count == 1, field.isEnabled,
              let window = app.windows.allElementsBoundByIndex.max(by: {
                  $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
              }) else {
            diagnostic("Expected exactly one enabled native Name TextField in the front Download Video sheet")
            return nil
        }
        let navigation = bar.frame, frame = field.frame, viewport = window.frame
        let forms = app.collectionViews.allElementsBoundByIndex + app.tables.allElementsBoundByIndex
        let owning = forms.filter { form in
            let bounds = form.frame
            return form.exists && usable(bounds) && bounds.contains(frame) &&
                form.textFields.matching(identifier: "streamOptions.name").count == 1
        }
        guard owning.count == 1, usable(navigation), usable(frame),
              viewport.insetBy(dx: -1, dy: -1).contains(frame),
              frame.minX >= navigation.minX - 1, frame.maxX <= navigation.maxX + 1,
              frame.minY >= navigation.maxY - 1, frame.width >= 20, frame.height >= 20 else {
            diagnostic("The actual native Name must be fully visible in its own Download Video form, below its header: \(frame)")
            return nil
        }
        // The focus touch must reach this measured field, rather than the
        // obscured detected-media panel or an offscreen text-field object.
        if let keyboard = visibleKeyboard() {
            guard keyboard.frame.intersection(frame).isEmpty else {
                diagnostic("The keyboard obscures the measured Native Name field"); return nil
            }
        }
        return (field, window, frame)
    }

    private func editNativeQualityName(_ name: String) -> Bool {
        guard let control = measuredNativeQualityName() else { return false }
        let field = control.field, frame = control.frame, viewport = control.window.frame
        let previous = field.value as? String ?? ""
        // Place the insertion point toward the trailing end of the actual text
        // field's measured bounds, past the existing short fixture name.
        let point = CGPoint(x: frame.minX + frame.width * 0.95, y: frame.midY)
        XCTAssertTrue(frame.contains(point) && viewport.contains(point))
        let report = XCTAttachment(string: "Native Name: \(frame); point \(point); original \(previous); AX hittable \(field.isHittable)\n" + field.debugDescription)
        report.name = "Measured native stream Name"; report.lifetime = .keepAlways; add(report)
        chromeShot("Before actual Native Name focus touch")
        control.window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - viewport.minX, dy: point.y - viewport.minY)).tap()
        // Actual typing must change the focused TextField to the exact requested
        // value; no direct SwiftUI model injection or guessed replacement.
        if !previous.isEmpty { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count)) }
        field.typeText(name)
        XCTAssertEqual(field.value as? String, name)
        chromeShot("Native Name after actual typing")
        return true
    }

    private func qualityHeld(_ name: String, nativeNameField: Bool = false) {
        let confirm = ui("streamOptions.download"), field = ui("streamOptions.name")
        _ = qualityHeader(.quality)
        if nativeNameField {
            guard editNativeQualityName(name) else { return }
            hideKeyboard()
            guard let actual = measuredNativeQualityName() else { return }
            XCTAssertEqual(actual.field.value as? String, name)
        } else {
            reveal(field); geometry(field, minimum: 20)
            let previous = field.value as? String ?? ""
            tap(field)
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
            if !previous.isEmpty { field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count)) }
            field.typeText(name)
            XCTAssertEqual(field.value as? String, name)
            hideKeyboard()
            reveal(field, down: false)
        }
        let originalChoices = visibleQualityChoices()
        let destinations = app.buttons.matching(identifier: "streamOptions.destination")
        let destination = destinations.firstMatch
        reveal(destination); geometry(destination)
        XCTAssertEqual(destinations.count, 1)
        XCTAssertTrue(destination.isEnabled && destination.label.contains("Change"))
        // Touch the visible trailing Change affordance in the real row. Its
        // generic centre tap previously landed above the final Save To bounds
        // after editing Name. The picker must open on this single touch.
        destination.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.72)).tap()
        let destinationBar = app.navigationBars[QualityPanel.destination.rawValue].firstMatch
        let select = destinationBar.buttons["destination.confirm"].firstMatch
        guard select.waitForExistence(timeout: 20) else {
            chromeShot("Destination did not open after one Change touch")
            let report = XCTAttachment(string: app.debugDescription)
            report.name = "Destination after single Change touch"; report.lifetime = .keepAlways; add(report)
            XCTFail("A single Change touch must open Choose a Folder"); return
        }
        // Tap the actual leading-edge native Cancel in the front destination header,
        // not the obscured Cancel of Download Video behind it.
        touchQualityHeaderEdge(.destination, cancel: true)
        XCTAssertTrue(select.waitForNonExistence(timeout: 15), "Actual destination picker must dismiss")
        XCTAssertTrue(destinationBar.waitForNonExistence(timeout: 15))
        actionable(confirm)
        _ = qualityHeader(.quality)
        // The original form and name should return intact, with no queued file yet.
        if nativeNameField {
            guard let actual = measuredNativeQualityName() else { return }
            XCTAssertEqual(actual.field.value as? String, name)
        } else {
            reveal(field, down: false)
            XCTAssertEqual(field.value as? String, name)
        }
        XCTAssertEqual(visibleQualityChoices(), originalChoices, "The same actual visible selected choices must survive destination cancellation")
        chromeShot("Original quality and name returned after destination cancel")
        setStartHeld()
        chromeShot("Held stream before actual confirming edge touch")
        touchQualityHeaderEdge(.quality, cancel: false)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 20), "Actual confirming edge must close the quality sheet")
        // Confirm itself presents Downloads. A second toolbar touch would dismiss
        // the already-open popover if its new accessibility tree was not ready yet.
        let queue = app.navigationBars["Downloads"].firstMatch
        XCTAssertTrue(queue.waitForExistence(timeout: 35), "Quality submission must present Downloads by itself")
        XCTAssertTrue(queue.buttons["downloads.menu"].firstMatch.waitForExistence(timeout: 20))
        let rows = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@",
                                                     "download.row", name + ","))
        let row = rows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        XCTAssertEqual(rows.count, 1); rowCount(1)
        ready(row); XCTAssertEqual(row.value as? String, "Paused"); XCTAssertTrue(row.label.contains("Paused"))
        let resume = row.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "play.fill", "Resume"))
        XCTAssertEqual(resume.count, 1); geometry(resume.firstMatch)
        chromeShot("Actual single named held stream after quality submit")
    }

    func testNativeQualityDestinationReturnAndHeldDownload() {
        openQuality(advanced: false)
        qualityHeld("Native-design-test", nativeNameField: true)
    }

    func testIndependentAdvancedQualityDestinationReturnAndHeldDownload() {
        openQuality(advanced: true)
        qualityHeld("Advanced-design-test")
    }
}
