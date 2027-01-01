import UIKit
import XCTest

/// A real recorded simulator regression: after the custom search Done, the keyboard vanished,
/// but the private root's left title/row remained clipped until the next navigation. AX existence
/// alone passed. Compare the same rendered root before and after, without a compensating touch.
@MainActor final class PrivateSearchViewportUITests: XCTestCase {
    private var app: XCUIApplication!
    private var previousOrientation: UIDeviceOrientation = .unknown

    override func setUp() async throws {
        continueAfterFailure = false
        previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchArguments = ["--look-ui-fixture", "--still-ui"]
        app.launch()
        XCTAssertTrue(tile("Films").waitForExistence(timeout: 45))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
    }
    override func tearDown() async throws {
        app?.terminate()
        if previousOrientation.isLandscape || previousOrientation.isPortrait { XCUIDevice.shared.orientation = previousOrientation }
    }
    private func tile(_ name: String) -> XCUIElement { app.descendants(matching: .any)["item." + name].firstMatch }
    private func button(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }
    private func touch(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(target.waitForExistence(timeout: 10), "missing \(target)", file: file, line: line)
        let box = target.frame, window = app.frame
        XCTAssertFalse(box.isEmpty, file: file, line: line)
        XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(CGPoint(x: box.midX, y: box.midY)), file: file, line: line)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: box.midX - window.minX, dy: box.midY - window.minY)).tap()
    }
    private func attach(_ screenshot: XCUIScreenshot, _ name: String) {
        let item = XCTAttachment(screenshot: screenshot); item.name = name; item.lifetime = .keepAlways; add(item)
    }
    private func detail(_ name: String, _ text: String) {
        let item = XCTAttachment(string: text); item.name = name; item.lifetime = .keepAlways; add(item)
    }
    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 8) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        return condition()
    }
    private func unlockSyntheticVault() {
        // A new temporary fixture, never the owner's existing data or passcode.
        for name in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] {
            if button("Parent folder").exists { touch(button("Parent folder")) }
            let target = tile(name)
            for _ in 0..<5 where !target.exists || !target.isHittable { app.swipeUp() }
            touch(target)
        }
        XCTAssertTrue(button("passcode.key.2").waitForExistence(timeout: 8))
        func enter() { for digit in "246813" { touch(button("passcode.key.\(digit)")) } }
        enter()
        if app.staticTexts["Enter It Again"].waitForExistence(timeout: 5) { enter() }
        XCTAssertTrue(button("library.lock").waitForExistence(timeout: 20))
        XCTAssertTrue(tile("Public").waitForExistence(timeout: 12))
    }

    /// Sample the visible left-side title, section label and stable Public row only. Ignore the status
    /// bar, toolbar glass and time, and any right-side controls. Normalize to a small RGB image so
    /// Retina scale, minor antialias changes and rendering of a few pixels are not exact-equality gates.
    /// No reference image from someone else's device or account is used.
    private func rootPixels(_ screenshot: XCUIScreenshot) -> [UInt8]? {
        let image = screenshot.image
        guard image.size.width > image.size.height else { return nil }
        let width = 400, height = Int((CGFloat(width) * image.size.height / image.size.width).rounded())
        guard height > 100 else { return nil }
        let size = CGSize(width: CGFloat(width), height: CGFloat(height))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let normalized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        let cropWidth = Int(Double(width) * 0.55), startY = Int(Double(height) * 0.10), bottom = Int(Double(height) * 0.38)
        let cropHeight = bottom - startY
        guard let cg = normalized.cgImage?.cropping(to: CGRect(x: 0, y: CGFloat(startY), width: CGFloat(cropWidth), height: CGFloat(cropHeight))) else { return nil }
        var result = [UInt8](repeating: 0, count: cropWidth * cropHeight * 4)
        let made = result.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cropWidth, height: cropHeight, bitsPerComponent: 8,
                                          bytesPerRow: cropWidth * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(cropWidth), height: CGFloat(cropHeight)))
            return true
        }
        return made ? result : nil
    }
    private func difference(_ before: [UInt8], _ after: [UInt8]) -> Double {
        guard before.count == after.count, !before.isEmpty, before.count.isMultiple(of: 4) else { return 1 }
        var changed = 0
        for i in stride(from: 0, to: before.count, by: 4) {
            let delta = max(abs(Int(before[i]) - Int(after[i])), abs(Int(before[i + 1]) - Int(after[i + 1])), abs(Int(before[i + 2]) - Int(after[i + 2])))
            if delta > 36 { changed += 1 }
        }
        return Double(changed) / Double(before.count / 4)
    }
    private func samePlace(_ actual: CGRect, _ expected: CGRect) -> Bool {
        !actual.isEmpty && abs(actual.minX - expected.minX) <= 3 && abs(actual.minY - expected.minY) <= 3 &&
            abs(actual.width - expected.width) <= 3 && abs(actual.height - expected.height) <= 3
    }

    func testPrivateRootReturnsToItsFullRenderedViewportAfterSearchDoneWithoutAnotherTouch() throws {
        unlockSyntheticVault()
        // Match the reported journey: the private root in List layout, no remaining search terms.
        touch(button("explorer.view")); let list = button("List")
        touch(list)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.09, dy: 0.92)).tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 8)); XCTAssertTrue(tile("Public").exists)
        let heading = app.staticTexts["Private Library"].firstMatch, row = tile("Public")
        let settings = button("place.settings"), lock = button("library.lock")
        XCTAssertTrue(heading.waitForExistence(timeout: 8)); XCTAssertTrue(settings.waitForExistence(timeout: 8))
        XCTAssertTrue(app.frame.contains(row.frame), "baseline row must be entirely inside the window")
        XCTAssertGreaterThanOrEqual(heading.frame.minX, app.frame.minX + 8, "baseline title must have its normal margin")
        XCTAssertFalse(lock.frame.intersects(settings.frame), "baseline settings and lock must be independent")

        // Capture a baseline only once the initial layout and actual pixels stop moving.
        // At most six seconds: no prolonged unconditional sleep.
        var beforeShot = XCUIScreen.main.screenshot()
        var before = try XCTUnwrap(rootPixels(beforeShot))
        var resting = false
        let baselineDeadline = Date().addingTimeInterval(6)
        while !resting && Date() < baselineDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            let next = XCUIScreen.main.screenshot(), pixels = try XCTUnwrap(rootPixels(next))
            resting = difference(before, pixels) < 0.005
            before = pixels; beforeShot = next
        }
        attach(beforeShot, "Before search - settled private root")
        XCTAssertTrue(resting, "could not establish a stable reference root")
        let expectedRow = row.frame, expectedHeading = heading.frame, expectedSettings = settings.frame, expectedLock = lock.frame
        let search = app.searchFields.firstMatch
        if !search.exists { touch(button("Search")) }
        touch(search); search.typeText("Projects")
        XCTAssertTrue(waitFor { search.value as? String == "Projects" })
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Projects".count))
        let done = button("search.dismissSuggestions"), suggestions = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "search.token.")).firstMatch
        XCTAssertTrue(suggestions.waitForExistence(timeout: 8)); XCTAssertTrue(done.waitForExistence(timeout: 8))
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(waitFor({ keyboard.exists && keyboard.frame.height > 120 }, timeout: 6), "software keyboard path was not exercised")
        attach(XCUIScreen.main.screenshot(), "Search filters and software keyboard before Done")
        touch(done)
        XCTAssertTrue(done.waitForNonExistence(timeout: 8)); XCTAssertTrue(suggestions.waitForNonExistence(timeout: 8))
        XCTAssertTrue(waitFor { !keyboard.exists || keyboard.frame.height <= 120 }, "Done did not dismiss the software keyboard")

        // No taps, swipes, Settings navigation, new focus or layout mutation occur here.
        // The earlier pass showed the root only repaired by pressing another control.
        var finalShot = XCUIScreen.main.screenshot()
        attach(finalShot, "First frame after keyboard and suggestions disappear")
        var fraction = difference(before, try XCTUnwrap(rootPixels(finalShot)))
        var attempts: [String] = []
        var matches = 0
        let deadline = Date().addingTimeInterval(8)
        repeat {
            finalShot = XCUIScreen.main.screenshot()
            fraction = difference(before, try XCTUnwrap(rootPixels(finalShot)))
            let rectsMatch = row.exists && heading.exists && settings.exists && lock.exists &&
                samePlace(row.frame, expectedRow) && samePlace(heading.frame, expectedHeading) &&
                samePlace(settings.frame, expectedSettings) && samePlace(lock.frame, expectedLock)
            attempts.append("\(attempts.count + 1): rendered-region changed fraction=\(fraction), geometryRestored=\(rectsMatch)")
            // At the reported clipped state the same crop changed >5% of pixels
            // by >36 channel levels, but normal settled reference frames changed <0.1%.
            // Two consecutive <2% comparisons tolerate minor redraw/AA difference.
            matches = fraction < 0.02 && rectsMatch ? matches + 1 : 0
            if matches >= 2 { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        attach(finalShot, "Settled root after Done - before any next action")
        detail("Viewport comparison", attempts.joined(separator: "\n") + "\n" + app.debugDescription)
        XCTAssertGreaterThanOrEqual(matches, 2, "Root never restored its actual rendered viewport after search Done (changed pixel fraction \(fraction))")
        XCTAssertFalse(lock.frame.intersects(settings.frame))
        // Only now prove the real visible settings hit target opens its own page.
        touch(settings)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["settings.appearance"].firstMatch.waitForExistence(timeout: 8))
        touch(button("page.back")); XCTAssertTrue(row.waitForExistence(timeout: 8))
    }
}
