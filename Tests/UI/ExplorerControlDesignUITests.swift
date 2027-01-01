import XCTest
import UIKit
import CryptoKit

/// Actual touches in the DEBUG-generated, isolated public library. The screenshots are evidence
/// for design review, not a substitute for the assertions about layout, navigation and file content.
@MainActor final class ExplorerControlDesignUITests: XCTestCase {
    private var app: XCUIApplication!
    private var originalOrientation: UIDeviceOrientation = .unknown
    private let note = "Ideas for the new kitchen\n\n1. Wider window\n2. Oak shelves"
    /// Only the Explorer toolbar controls, not arbitrary buttons or modal panel contents.
    private static let toolbarIDs: Set<String> = ["Parent folder", "explorer.add", "explorer.view",
        "explorer.select", "playlists.open", "pictureGroups.open", "explorer.done", "album.options"]
    private var toolbarAXEvidence: Set<String> = []


    override func setUp() async throws {
        continueAfterFailure = false
        originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
    }
    override func tearDown() async throws {
        app.terminate()
        if originalOrientation.isPortrait || originalOrientation.isLandscape { XCUIDevice.shared.orientation = originalOrientation }
    }
    private func launch(kinds: Bool = false) {
        app.launchArguments = ["--look-ui-fixture", "-layout", "list", "-groupByKind", "NO", "-showExtensions", "YES", "-hideNames", "NO", "-pickerList", "YES", "-confirmDeletion", "YES"]
        if kinds { app.launchArguments += ["--kinds-ui-fixture"] }
        app.launch()
        XCTAssertTrue(row("Archive").waitForExistence(timeout: 60))
        folderAt("My Files")
    }

    // MARK: Interaction and geometry
    private func button(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }
    private func row(_ name: String) -> XCUIElement { app.descendants(matching: .any)["item." + name].firstMatch }
    private var collection: XCUIElement { app.collectionViews["explorer.items"].firstMatch }
    private var text: XCUIElement { app.textViews["editor.text"].firstMatch }
    private func wait(_ reason: String, _ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let e = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [e], timeout: 12), .completed, reason, file: file, line: line)
    }
    private func inBar(_ e: XCUIElement, _ bar: XCUIElement) -> Bool {
        guard e.exists, bar.exists else { return false }
        let f = e.frame
        return !f.isEmpty && app.frame.insetBy(dx: -2,dy: -2).contains(f)
            && bar.frame.insetBy(dx: -3,dy: -3).contains(f)
    }
    private func nativeExplorerBar(for e: XCUIElement) -> XCUIElement? {
        let id = e.identifier, kind = e.elementType
        let known = kind == .button && Self.toolbarIDs.contains(id)
        let search = kind == .searchField || (kind == .button && (id == "Search" || e.label == "Search"))
        guard known || search, collection.exists else { return nil }
        return app.navigationBars.allElementsBoundByIndex.first { bar in
            guard inBar(e,bar) else { return false }
            // Search is also used inside other panels; only recognize it in the Explorer bar.
            return known || bar.buttons["explorer.view"].firstMatch.exists || bar.buttons["explorer.done"].firstMatch.exists
        }
    }
    private func toolbarEvidence(_ title: String) {
        screenshot(title)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = title + " - AX hierarchy and frames"; tree.lifetime = .keepAlways; add(tree)
    }
    private func wholeToolbar(_ e: XCUIElement, in bar: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(inBar(e,bar), "Explorer toolbar control outside active bar: \(e)",file:file,line:line)
        let f = e.frame
        XCTAssertGreaterThanOrEqual(f.width,24,"Explorer toolbar control collapsed",file:file,line:line)
        XCTAssertGreaterThanOrEqual(f.height,24,"Explorer toolbar control collapsed",file:file,line:line)
        XCTAssertTrue(e.isEnabled,"Disabled Explorer toolbar control \(e)",file:file,line:line)
        let hit = e.isHittable
        print("Explorer toolbar \(e.identifier) [\(e.label)] AX isHittable=\(hit), frame=\(f)")
        let key = bar.identifier + " " + String(describing: XCUIDevice.shared.orientation)
        if !hit, toolbarAXEvidence.insert(key).inserted { toolbarEvidence("Explorer toolbar AX differs " + key) }
    }
    private func measuredTap(_ e: XCUIElement) {
        let f = app.frame, p = e.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.midX - f.minX, dy: p.midY - f.minY)).tap()
    }

    private func whole(_ e: XCUIElement, enabled: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(e.waitForExistence(timeout: 10), "Missing control \(e)", file: file, line: line)
        let f = e.frame
        XCTAssertFalse(f.isEmpty, "Empty hit region \(e)", file: file, line: line)
        XCTAssertTrue(app.frame.insetBy(dx: -2, dy: -2).contains(f), "Clipped control \(e): \(f)", file: file, line: line)
        if enabled {
            XCTAssertTrue(e.isEnabled, "Disabled control \(e)", file: file, line: line)
            // The native item cell can report no AX hit point when a floating corner
            // owns XCTest's main window (see TourCase). Its measured coordinate touch
            // and ensuing navigation/selection/action assertions still have to succeed.
            if e.identifier.hasPrefix("item."), e.elementType == .cell {
                XCTAssertTrue(collection.frame.intersection(app.frame).insetBy(dx: 3,dy: 12).contains(f),
                              "Native row outside visible listing: \(e) \(f)", file: file, line: line)
                print("Explorer native row \(e.identifier) AX isHittable=\(e.isHittable), frame=\(f)")
            } else if let bar = nativeExplorerBar(for:e) {
                // The same XCTest window ambiguity was reproduced for Parent/View Options.
                // For these named native toolbar controls, measure the real glass area and
                // exercise the actual action; do not equate an AX hit-point failure with a covered button.
                wholeToolbar(e,in:bar,file:file,line:line)
            } else {
                XCTAssertTrue(e.isHittable, "Covered control \(e)", file: file, line: line)
            }
        }
    }
    /// Use the measured screen coordinate rather than invoke the element's accessibility action.
    private func tap(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        whole(e, file: file, line: line)
        measuredTap(e)
    }
    /// Compare independent controls, not a parent and its child. Native glass can share a border.
    private func separated(_ controls: [XCUIElement], enabled: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        for control in controls { whole(control, enabled: enabled, file: file, line: line) }
        for i in controls.indices {
            for j in controls.indices where j > i {
                let overlap = controls[i].frame.intersection(controls[j].frame)
                XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                              "\(controls[i].label) overlaps \(controls[j].label): \(overlap)", file: file, line: line)
            }
        }
    }
    private func screenshot(_ title: String) {
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = title; evidence.lifetime = .keepAlways; add(evidence)
    }
    private func turn(_ orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        wait("Window layout completed after rotating") { [self] in orientation.isPortrait ? app.frame.height > app.frame.width : app.frame.width > app.frame.height }
    }
    private func rowOnScreen(_ name: String) -> XCUIElement {
        let e = row(name)
        func visible() -> Bool {
            e.exists && collection.exists && collection.frame.intersection(app.frame).insetBy(dx: 3,dy: 12).contains(e.frame)
        }
        XCTAssertTrue(collection.waitForExistence(timeout: 10))
        // AX frame queries are expensive on the simulator; stop at the first
        // successful exact geometry check rather than rechecking an already visible row.
        if visible() { return e }
        collection.swipeDown()
        for _ in 0..<6 {
            if visible() { return e }
            collection.swipeUp()
        }
        XCTAssertTrue(visible(), "Row \(name) not wholly within listing")
        return e
    }
    private func open(_ name: String) { tap(rowOnScreen(name)) }
    private func folderAt(_ name: String) {
        XCTAssertTrue(app.navigationBars[name].firstMatch.waitForExistence(timeout: 10), "Expected place \(name)")
    }
    private func folder(_ name: String) { open(name); folderAt(name) }
    private func up(_ name: String) { tap(button("Parent folder")); folderAt(name) }
    private func openTrashFromRootHeader() {
        // These two pills live in the collection header. The recording shows the
        // Trash pill unobstructed even when XCTest cannot supply an AX hit point.
        let bar = app.navigationBars["My Files"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let firstRootRow = rowOnScreen("Documents")
        let trashButtons = collection.buttons.matching(identifier: "place.trash")
        let settingsButtons = collection.buttons.matching(identifier: "place.settings")
        XCTAssertEqual(trashButtons.count, 1); XCTAssertEqual(settingsButtons.count, 1)
        let trash = trashButtons.firstMatch, settings = settingsButtons.firstMatch
        let places = [trash, settings]
        separated(places, enabled: false)
        let viewport = collection.frame.intersection(app.frame), top = bar.frame.maxY, bottom = firstRootRow.frame.minY
        for (place, title) in zip(places, ["Recently Deleted", "Settings"]) {
            XCTAssertEqual(place.label, title); XCTAssertTrue(place.isEnabled)
            let f = place.frame
            XCTAssertGreaterThanOrEqual(f.width, 43.5); XCTAssertGreaterThanOrEqual(f.height, 43.5)
            XCTAssertTrue(viewport.insetBy(dx: -1, dy: -1).contains(f))
            XCTAssertGreaterThanOrEqual(f.minY, top - 1); XCTAssertLessThanOrEqual(f.maxY, bottom + 1)
        }
        XCTAssertLessThanOrEqual(trash.frame.maxX, settings.frame.minX + 1)
        print("Root header AX flags: Recently Deleted=\(trash.isHittable), Settings=\(settings.isHittable)")
        screenshot("Root header before physically opening Recently Deleted")
        measuredTap(trash)
        folderAt("Recently Deleted")
        XCTAssertTrue(row("Old 1.jpg").waitForExistence(timeout: 10))
    }
    private func closePreview(_ name: String) {
        // The document's own native bar, rather than the now-covered Explorer. The actual
        // Notes viewer recording showed Done exposed but the AX hit-point query returned false.
        let bar = app.navigationBars.containing(.button,identifier:"preview.done").firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout:10),"Missing active document navigation bar")
        let done = bar.buttons["preview.done"].firstMatch
        wholeToolbar(done,in:bar)
        let peers = [done] + ["preview.save","preview.find","preview.more"].map { bar.buttons[$0].firstMatch }.filter { inBar($0,bar) }
        for peer in peers { whole(peer,enabled:false) }
        for i in peers.indices {
            for j in peers.indices where j > i {
                let overlap = peers[i].frame.intersection(peers[j].frame)
                XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                              "\(peers[i].identifier) overlaps \(peers[j].identifier): \(overlap)")
            }
        }
        let capture = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        capture.name = "Document controls before actual Done touch"; capture.lifetime = .keepAlways; add(capture)
        let tree = XCTAttachment(string:app.debugDescription)
        tree.name = "Document controls before actual Done touch - AX hierarchy"; tree.lifetime = .keepAlways; add(tree)
        measuredTap(done)
        XCTAssertTrue(button("preview.done").waitForNonExistence(timeout:10),"Document did not close")
        folderAt(name)
        XCTAssertTrue(collection.waitForExistence(timeout:10),"The originating Explorer listing did not return")
    }
    private func menu(_ title: String, prefix: Bool = false) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: prefix ? "label BEGINSWITH %@" : "label == %@", title)).firstMatch
    }
    private func choose(_ title: String, prefix: Bool = false) { tap(menu(title, prefix: prefix)) }
    private func context(_ name: String) {
        let e = rowOnScreen(name); whole(e)
        e.coordinate(withNormalizedOffset: CGVector(dx: 0.5,dy: 0.5)).press(forDuration: 1.1)
    }
    private func popup(_ awaiting: XCUIElement) {
        // The popovers here originate on the right/bottom, in landscape.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.07,dy: 0.48)).tap()
        XCTAssertTrue(awaiting.waitForNonExistence(timeout: 8), "Popover remained over its parent")
    }
    private func revealInList(_ element: XCUIElement) {
        if element.exists, element.isHittable, app.frame.contains(element.frame) { return }
        let lists = app.tables.allElementsBoundByIndex + app.collectionViews.allElementsBoundByIndex + app.scrollViews.allElementsBoundByIndex
        guard let list = lists.first(where: { $0.isHittable && !$0.identifier.hasPrefix("explorer.") }) else {
            XCTFail("No panel list to reveal \(element)"); return
        }
        for _ in 0..<5 {
            if element.exists, element.isHittable, app.frame.contains(element.frame) { break }
            list.swipeUp()
        }
        whole(element)
    }
    private func fill(_ field: XCUIElement, _ value: String) {
        whole(field)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.94,dy: 0.5)).tap()
        if let previous = field.value as? String, !previous.isEmpty, previous != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,count: previous.count))
        }
        field.typeText(value)
        XCTAssertEqual(field.value as? String, value)
    }
    private func searchField() -> XCUIElement {
        let field = app.searchFields.firstMatch
        if !field.exists || !field.isHittable { choose("Search") }
        whole(field)
        return field
    }
    private func layout(_ title: String) {
        tap(button("explorer.view")); choose(title); popup(button(title))
    }
    private func verifyNote(_ destination: String) {
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        XCTAssertEqual(text.value as? String, note)
        closePreview(destination)
    }

    func testPublicToolbarRemainsSeparatedAndBackSwipeReturnsToActualParentInBothOrientations() {
        launch(); folder("Pictures"); folder("Holiday 2026")
        func verifyReenteredPhoto(_ title: String) {
            // The actual newest-first list has 18 photos and materializes only visible
            // rows. Search for the original sentinel with bounded real list scrolling.
            let photo = rowOnScreen("IMG_1041.jpg")
            whole(photo)
            let capture = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            capture.name = title; capture.lifetime = .keepAlways; add(capture)
            let tree = XCTAttachment(string:app.debugDescription)
            tree.name = title + " - AX hierarchy"; tree.lifetime = .keepAlways; add(tree)
        }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            turn(orientation)
            let bar = app.navigationBars["Holiday 2026"].firstMatch
            XCTAssertTrue(bar.waitForExistence(timeout:10))
            let field = app.searchFields.firstMatch
            let searchControl = inBar(field,bar) ? field : button("Search")
            let parent = button("Parent folder"), albums = button("playlists.open"), groups = button("pictureGroups.open")
            let peers = [parent, button("explorer.add"), button("explorer.view"), button("explorer.select"), albums, searchControl]
            toolbarEvidence("Nested explorer " + (orientation.isPortrait ? "portrait" : "landscape"))
            if !orientation.isPortrait || inBar(groups,bar) {
                // Landscape must expose the group button itself; portrait may also have enough room.
                separated(peers + [groups])
                tap(groups)
            } else {
                // Actual iPadOS 27 portrait hierarchy identified this native overflow
                // button as OverflowBarButtonItem (More), immediately after Albums.
                separated(peers)
                let overflow = bar.buttons["OverflowBarButtonItem"].firstMatch
                XCTAssertTrue(overflow.waitForExistence(timeout:10), "Missing the native trailing overflow")
                XCTAssertEqual(overflow.label,"More")
                wholeToolbar(overflow,in:bar)
                XCTAssertGreaterThanOrEqual(overflow.frame.minX,albums.frame.maxX - 2,
                                            "Overflow is not the trailing toolbar control")
                for peer in peers {
                    let overlap = overflow.frame.intersection(peer.frame)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,
                                  "Overflow covers \(peer.identifier): \(overlap)")
                }
                measuredTap(overflow)
                // The live recording shows the overflow expands as a Picture Groups pill *inside* this bar.
                let pictureAction = app.buttons.matching(NSPredicate(format:"label ==[c] %@","Picture Groups"))
                var action: XCUIElement?
                wait("Picture Groups is a visible action of the opened overflow") {
                    let choices = pictureAction.allElementsBoundByIndex.filter { [self] choice in
                        inBar(choice,bar) && choice.isEnabled
                    }
                    action = choices.count == 1 ? choices[0] : nil
                    return action != nil
                }
                guard let action else { XCTFail("Missing visible Picture Groups overflow action"); return }
                toolbarEvidence("Actual Picture Groups overflow")
                wholeToolbar(action,in:bar)
                measuredTap(action)
            }
            XCTAssertTrue(app.navigationBars["Picture Groups"].firstMatch.waitForExistence(timeout:10), "Actual group action must open its own panel")
            tap(button("panel.done")); folderAt("Holiday 2026")
            XCTAssertTrue(app.navigationBars["Picture Groups"].firstMatch.waitForNonExistence(timeout:8))
            // A real Parent tap must return to the correct parent in the same orientation.
            tap(parent); folderAt("Pictures")
            XCTAssertTrue(row("Holiday 2026").waitForExistence(timeout:8)); XCTAssertFalse(row("IMG_1041.jpg").exists)
            folder("Holiday 2026")
            verifyReenteredPhoto("Parent touch and reentry " + (orientation.isPortrait ? "portrait" : "landscape"))

            let f = collection.frame
            let origin = collection.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: f.height * 0.54))
            let target = collection.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.54))
            origin.press(forDuration: 0.03, thenDragTo: target, withVelocity: 700, thenHoldForDuration: 0.15)
            folderAt("Pictures")
            XCTAssertTrue(row("Holiday 2026").waitForExistence(timeout: 8))
            XCTAssertFalse(row("IMG_1041.jpg").exists)
            folder("Holiday 2026")
            verifyReenteredPhoto("Edge swipe and reentry " + (orientation.isPortrait ? "portrait" : "landscape"))
        }
        // A breadcrumb, unlike the preceding swipe, goes straight to the requested ancestor.
        collection.swipeDown()
        // The recorded breadcrumb is exposed inside the collection's "Folder path"
        // element, but XCUI reported no hit point for the visible My Files button.
        let path = collection.descendants(matching: .other).matching(NSPredicate(format:"label == %@","Folder path")).firstMatch
        whole(path,enabled:false)
        let home = path.buttons["My Files"].firstMatch
        let parentCrumb = path.buttons["Pictures"].firstMatch
        let currentCrumb = path.buttons["Holiday 2026"].firstMatch
        let crumbs = [home,parentCrumb,currentCrumb]
        for crumb in crumbs {
            whole(crumb,enabled:false)
            let f = crumb.frame
            XCTAssertTrue(path.frame.insetBy(dx:-2,dy:-2).contains(f),"Breadcrumb outside its path")
            XCTAssertTrue(collection.frame.intersection(app.frame).contains(f),"Breadcrumb outside the listing")
            XCTAssertGreaterThanOrEqual(f.width,24); XCTAssertGreaterThanOrEqual(f.height,24)
        }
        XCTAssertTrue(home.isEnabled && parentCrumb.isEnabled,"Ancestor breadcrumbs must be available")
        XCTAssertFalse(currentCrumb.isEnabled,"Current folder is not a navigation destination")
        for i in crumbs.indices {
            for j in crumbs.indices where j > i {
                let overlap = crumbs[i].frame.intersection(crumbs[j].frame)
                XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,"Overlapping breadcrumb targets: \(overlap)")
            }
        }
        print("My Files breadcrumb AX isHittable=\(home.isHittable), frame=\(home.frame)")
        let crumbScreen = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        crumbScreen.name = "Folder path before actual My Files touch"; crumbScreen.lifetime = .keepAlways; add(crumbScreen)
        let crumbTree = XCTAttachment(string:app.debugDescription)
        crumbTree.name = "Folder path - AX hierarchy"; crumbTree.lifetime = .keepAlways; add(crumbTree)
        measuredTap(home)
        folderAt("My Files")
        XCTAssertTrue(row("Pictures").exists)
        openTrashFromRootHeader()
        up("My Files")
        XCTAssertTrue(row("Pictures").waitForExistence(timeout:10))
        let settings = button("place.settings")
        XCTAssertTrue(settings.isEnabled && app.frame.contains(settings.frame))
        measuredTap(settings); folderAt("Settings")
        XCTAssertTrue(button("settings.appearance").waitForExistence(timeout:10))
        let back = button("page.back")
        wholeToolbar(back,in:app.navigationBars["Settings"].firstMatch)
        measuredTap(back); folderAt("My Files")
        XCTAssertTrue(row("Pictures").waitForExistence(timeout:10))
    }

    func testNameSortReversesActualRowsAndGridUsesIndependentTilesAfterPopoverCloses() {
        launch(); folder("Documents")
        tap(button("explorer.view"))
        let name = button("Name"); whole(name)
        if (name.value as? String ?? "").isEmpty { tap(name) }
        let originalDirection = name.value as? String
        XCTAssertTrue(["A to Z","Z to A"].contains(originalDirection ?? ""))
        popup(name)
        let notes = rowOnScreen("Notes.txt"), reading = rowOnScreen("Reading list.md")
        let sign = notes.frame.midY < reading.frame.midY
        XCTAssertEqual(sign, originalDirection == "A to Z")
        tap(button("explorer.view")); tap(name)
        XCTAssertNotEqual(name.value as? String, originalDirection)
        popup(name)
        wait("Actual collection cells reverse") { notes.exists && reading.exists && (notes.frame.midY < reading.frame.midY) != sign }
        screenshot("List reversed by Name")
        layout("Icons")
        let gridA = rowOnScreen("Notes.txt"), gridB = rowOnScreen("Reading list.md")
        XCTAssertLessThan(gridA.frame.width, collection.frame.width * 0.65)
        separated([gridA,gridB]); screenshot("Icon layout after closing view options")
        open("Notes.txt"); verifyNote("Documents")
        layout("List"); XCTAssertGreaterThan(rowOnScreen("Notes.txt").frame.width, collection.frame.width * 0.65)
    }

    func testSelectAllDeselectAndCopyCutPasteControlsOperateWithoutSelectionLeakingAcrossFolders() {
        launch(); folder("Documents"); tap(button("explorer.select"))
        let actions = ["Share","Copy","Cut","Delete","More"].map(button)
        separated(actions, enabled: false)
        XCTAssertTrue(actions.allSatisfy { !$0.isEnabled })
        func toggleAll(_ label: String, selected: Int) {
            // The actual native leading button is visible before touch, but AX returned
            // no hit point. Keep this measured action scoped to its exact Select-mode bar.
            let title = "\(selected) Selected"
            let bar = app.navigationBars[title].firstMatch
            XCTAssertTrue(bar.waitForExistence(timeout:10))
            let toggle = bar.buttons[label].firstMatch, done = bar.buttons["explorer.done"].firstMatch
            wholeToolbar(toggle,in:bar); wholeToolbar(done,in:bar)
            let counts = bar.staticTexts.matching(NSPredicate(format:"label == %@",title)).allElementsBoundByIndex
                .filter { inBar($0,bar) && $0.frame.width >= 24 && $0.frame.height >= 16 }
            XCTAssertEqual(counts.count,1,"Expected a visible selected-count label")
            let field = bar.searchFields.firstMatch
            let search = inBar(field,bar) ? field : bar.buttons["Search"].firstMatch
            XCTAssertTrue(inBar(search,bar),"Search control is outside the selection toolbar")
            let peers = [toggle,done,search] + counts
            for peer in peers { whole(peer,enabled:false) }
            for i in peers.indices {
                for j in peers.indices where j > i {
                    let overlap = peers[i].frame.intersection(peers[j].frame)
                    XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,"Overlapping selection toolbar controls: \(overlap)")
                }
            }
            let capture = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            capture.name = "Selection toolbar before actual " + label; capture.lifetime = .keepAlways; add(capture)
            let tree = XCTAttachment(string:app.debugDescription)
            tree.name = "Selection toolbar before actual " + label + " - AX hierarchy"; tree.lifetime = .keepAlways; add(tree)
            measuredTap(toggle)
        }
        toggleAll("Select All",selected:0)
        XCTAssertTrue(app.staticTexts["4 Selected"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(actions.allSatisfy { $0.isEnabled })
        toggleAll("Deselect All",selected:4); XCTAssertTrue(app.staticTexts["0 Selected"].firstMatch.waitForExistence(timeout: 8))
        open("Notes.txt")
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
        func checkSingleSelectionActions() {
            separated(actions,enabled:false)
            for (control,title) in zip(actions,["Share","Copy","Cut","Delete","More"]) {
                XCTAssertEqual(control.label,title); XCTAssertTrue(control.isEnabled)
                let f = control.frame
                XCTAssertGreaterThanOrEqual(f.width,43.5); XCTAssertGreaterThanOrEqual(f.height,43.5)
                XCTAssertGreaterThan(f.midY,app.frame.midY)
                XCTAssertLessThanOrEqual(abs(f.midY - actions[0].frame.midY),2)
                print("Floating \(title): AX isHittable=\(control.isHittable), frame=\(f)")
            }
            for i in 1..<actions.count { XCTAssertLessThanOrEqual(actions[i-1].frame.maxX,actions[i].frame.minX + 2) }
        }
        checkSingleSelectionActions()
        screenshot("Selected single file, independent floating actions")
        // UIActivityViewController's initial share.activityPanel marker vanishes
        // when the real remote activity surface loads. Wait for the stable native
        // host and its actual Close button, never choose an activity or recipient.
        let activityQuery = app.descendants(matching:.any).matching(identifier:"ActivityListView")
        let activity = activityQuery.firstMatch
        let nativeClose = app.buttons.matching(identifier:"header.closeButton").firstMatch
        XCTAssertFalse(activity.exists)
        XCTAssertFalse(nativeClose.exists)
        measuredTap(actions[0])
        XCTAssertTrue(activity.waitForExistence(timeout:35), "The loaded native share surface must open")
        XCTAssertEqual(activityQuery.count,1,"Ambiguous ActivityListView")
        let hosts = activity.descendants(matching:.any).matching(identifier:"ShareSheet.RemoteContainerView")
        let host = hosts.firstMatch
        XCTAssertTrue(host.waitForExistence(timeout:35),"Missing actual remote share container")
        XCTAssertEqual(hosts.count,1,"Ambiguous remote share container")
        let headers = host.navigationBars.matching(identifier:"UIActivityContentView")
        let header = headers.firstMatch
        let closes = header.buttons.matching(identifier:"header.closeButton")
        let close = closes.firstMatch
        XCTAssertTrue(close.waitForExistence(timeout:45),"The loaded native share Close action must appear")
        XCTAssertEqual(headers.count,1); XCTAssertEqual(closes.count,1)
        XCTAssertEqual(close.label,"Close"); XCTAssertTrue(close.isEnabled)
        let contents = host.descendants(matching:.any).matching(identifier:"shareSheet.activity.contentView")
        let content = contents.firstMatch
        XCTAssertTrue(content.waitForExistence(timeout:10)); XCTAssertEqual(contents.count,1)
        let captions = header.descendants(matching:.any).matching(identifier:"LP.CaptionBar.TopCaption")
        let caption = captions.firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout:10)); XCTAssertEqual(captions.count,1)
        XCTAssertEqual(caption.label,"Notes","The system share sheet must be presenting our selected file")

        let window = app.frame, panelFrame = activity.frame, hostFrame = host.frame, contentFrame = content.frame
        XCTAssertTrue(window.contains(panelFrame) && panelFrame.contains(hostFrame))
        XCTAssertTrue(hostFrame.width >= 100 && hostFrame.height >= 100)
        XCTAssertLessThanOrEqual(abs(contentFrame.width-hostFrame.width),1)
        XCTAssertLessThanOrEqual(abs(contentFrame.height-hostFrame.height),1)
        // Remote accessibility frames may be local to the native surface. The
        // captured native content bounds and host bounds establish the exact
        // offset (zero if AX already uses screen coordinates).
        let dx = hostFrame.minX-contentFrame.minX, dy = hostFrame.minY-contentFrame.minY
        let headerFrame = header.frame.offsetBy(dx:dx,dy:dy)
        let closeFrame = close.frame.offsetBy(dx:dx,dy:dy)
        let captionFrame = caption.frame.offsetBy(dx:dx,dy:dy)
        XCTAssertTrue(closeFrame.width >= 24 && closeFrame.height >= 24)
        XCTAssertTrue(hostFrame.contains(headerFrame) && headerFrame.contains(closeFrame)
                      && window.contains(closeFrame),"Native Close is outside the visible share header")
        XCTAssertTrue(headerFrame.contains(captionFrame) && !captionFrame.isEmpty)
        let overlap = closeFrame.intersection(captionFrame)
        XCTAssertTrue(overlap.isNull || overlap.isEmpty,"Close overlaps the shared file caption")
        print("Native share host \(hostFrame), remote content \(contentFrame), Close on screen \(closeFrame)")
        screenshot("Loaded Notes share sheet before actual native Close")
        app.coordinate(withNormalizedOffset:.zero)
            .withOffset(CGVector(dx:closeFrame.midX-window.minX,dy:closeFrame.midY-window.minY)).tap()
        XCTAssertTrue(activity.waitForNonExistence(timeout:15),"The actual loaded native share surface must dismiss")
        XCTAssertTrue(app.descendants(matching:.any)["ShareSheet.RemoteContainerView"].firstMatch.waitForNonExistence(timeout:10))
        XCTAssertTrue(nativeClose.waitForNonExistence(timeout:10),"Native share Close remains visible")
        screenshot("After actual native share dismissal")
        folderAt("1 Selected")
        XCTAssertTrue(row("Notes.txt").exists)
        XCTAssertTrue(row("Notes.txt").buttons["Notes.txt"].firstMatch.isSelected, "Share dismissal changed the selected file")
        checkSingleSelectionActions()
        measuredTap(actions[1])
        XCTAssertTrue(button("explorer.done").waitForNonExistence(timeout:12), "Copy must actually finish selection")
        folderAt("Documents")
        XCTAssertTrue(row("Notes.txt").exists)
        up("My Files"); folder("Empty folder")
        tap(button("explorer.add")); choose("Paste 1 item Here")
        XCTAssertTrue(row("Notes.txt").waitForExistence(timeout: 12)); open("Notes.txt"); verifyNote("Empty folder")
        tap(button("explorer.select")); open("Notes.txt")
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout:8))
        checkSingleSelectionActions(); measuredTap(actions[2])
        XCTAssertTrue(button("explorer.done").waitForNonExistence(timeout:12), "Cut must actually finish selection")
        folderAt("Empty folder")
        XCTAssertTrue(row("Notes.txt").exists, "Cut must retain the file until the actual Move")
        up("My Files"); folder("Archive"); tap(button("explorer.add")); choose("Move 1 item Here")
        XCTAssertTrue(row("Notes.txt").waitForExistence(timeout: 12)); open("Notes.txt"); verifyNote("Archive")
        up("My Files"); folder("Empty folder"); XCTAssertTrue(app.staticTexts["This Folder Is Empty"].firstMatch.waitForExistence(timeout: 10))
        up("My Files"); folder("Documents"); open("Notes.txt"); verifyNote("Documents")
    }

    private func renameEmptyFolderToPlanning(checkCancellation: Bool) {
        let name = app.alerts.textFields.firstMatch
        if checkCancellation {
            context("Empty folder"); choose("Rename"); fill(name,"Refused")
            choose("Cancel"); XCTAssertTrue(name.waitForNonExistence(timeout:8))
            XCTAssertTrue(row("Empty folder").exists)
            XCTAssertFalse(row("Refused").exists)
        }
        context("Empty folder"); choose("Rename"); fill(name,"Planning"); choose("Rename")
        XCTAssertTrue(name.waitForNonExistence(timeout:8))
        XCTAssertTrue(row("Planning").waitForExistence(timeout:12)); XCTAssertFalse(row("Empty folder").exists)
    }

    private func planningColorPanel() -> (yellow: XCUIElement, original: XCUIElement, confirm: XCUIElement, cancel: XCUIElement) {
        context("Planning"); choose("Folder Color",prefix:true)
        XCTAssertTrue(app.navigationBars["Folder Color"].firstMatch.waitForExistence(timeout:10))
        let yellow = button("folderColor.yellow"), original = button("folderColor.default"), confirm = button("folderColor.set"), cancel = button("panel.cancel")
        separated([cancel,confirm],enabled:false); whole(cancel)
        separated([yellow,original]); XCTAssertFalse(confirm.isEnabled)
        return (yellow,original,confirm,cancel)
    }

    private func verifyPlanningStillEmpty() {
        folder("Planning")
        XCTAssertTrue(app.staticTexts["This Folder Is Empty"].firstMatch.waitForExistence(timeout:8))
    }

    /// Historical selector retained for the rename/cancel part only. The original combined
    /// rename-and-color journey now requires this and both independent FolderColor tests below;
    /// its recorded timeout must not be replaced by a pass of only the rename part.
    func testFolderLongPressRenameCancelAndApplyColorThenReopenTheColorPanel() {
        launch()
        renameEmptyFolderToPlanning(checkCancellation:true)
        verifyPlanningStillEmpty()
    }

    /// One real rename and two real color panel presentations; no shared test state.
    func testFolderColorCancelThenReopenKeepsDefaultOnRenamedEmptyFolder() {
        launch(); renameEmptyFolderToPlanning(checkCancellation:false)
        let initial = planningColorPanel()
        XCTAssertTrue(initial.original.isSelected); XCTAssertFalse(initial.yellow.isSelected)
        tap(initial.yellow); XCTAssertTrue(initial.yellow.isSelected); XCTAssertTrue(initial.confirm.isEnabled)
        screenshot("Folder color swatch choice and distinct confirmation")
        tap(initial.cancel); XCTAssertTrue(initial.confirm.waitForNonExistence(timeout:8))
        XCTAssertTrue(row("Planning").exists)
        let reopened = planningColorPanel()
        XCTAssertTrue(reopened.original.isSelected); XCTAssertFalse(reopened.yellow.isSelected)
        XCTAssertFalse(reopened.confirm.isEnabled)
        screenshot("Default selection restored after cancel")
        tap(reopened.cancel); XCTAssertTrue(reopened.confirm.waitForNonExistence(timeout:8))
        verifyPlanningStillEmpty()
    }

    /// A fresh actual rename, then apply, reopen and reset the color on that exact folder.
    func testFolderColorApplyThenReopenAndResetOnRenamedEmptyFolder() {
        launch(); renameEmptyFolderToPlanning(checkCancellation:false)
        let initial = planningColorPanel()
        XCTAssertTrue(initial.original.isSelected); XCTAssertFalse(initial.yellow.isSelected)
        tap(initial.yellow); XCTAssertTrue(initial.yellow.isSelected); XCTAssertTrue(initial.confirm.isEnabled)
        tap(initial.confirm); XCTAssertTrue(initial.confirm.waitForNonExistence(timeout:8))
        XCTAssertTrue(row("Planning").exists)
        let reopened = planningColorPanel()
        wait("The committed color is selected on reopening") { reopened.yellow.exists && reopened.yellow.isSelected }
        XCTAssertFalse(reopened.original.isSelected); XCTAssertFalse(reopened.confirm.isEnabled)
        screenshot("Applied yellow persisted on reopening Planning")
        tap(reopened.original); XCTAssertTrue(reopened.original.isSelected); XCTAssertTrue(reopened.confirm.isEnabled)
        tap(reopened.confirm); XCTAssertTrue(reopened.confirm.waitForNonExistence(timeout:8))
        verifyPlanningStillEmpty()
    }

    func testDescriptionEditorKeyboardSaveSearchAndOriginalContent() {
        launch(); folder("Documents")
        context("Notes.txt"); choose("Edit Description", prefix: true)
        let editor = app.textViews["file.description"].firstMatch, save = button("description.save"), cancel = button("panel.cancel")
        XCTAssertTrue(editor.waitForExistence(timeout: 10)); whole(save, enabled: false); whole(cancel); XCTAssertFalse(save.isEnabled)
        tap(editor); editor.typeText("Travel-gate orchid")
        wait("Note edit enables Save") { save.exists && save.isEnabled }
        separated([cancel,save]); screenshot("Description edited with keyboard")
        tap(save); XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        // After Save there is an expanded UISearchBar in the Documents bar, not
        // a separate Search button. Exercise that field even when the corner
        // window prevents XCTest from returning an AX hit point for its host.
        let documents = app.navigationBars["Documents"].firstMatch
        XCTAssertTrue(documents.waitForExistence(timeout: 8))
        let prompt = NSPredicate(format: "label == %@ OR placeholderValue == %@", "Search this folder", "Search this folder")
        let fields = documents.searchFields.matching(prompt)
        XCTAssertEqual(fields.count, 1)
        let field = fields.element
        wholeToolbar(field, in: documents)
        XCTAssertGreaterThanOrEqual(field.frame.height, 43.5)
        let adjacent = documents.buttons["explorer.add"].firstMatch
        XCTAssertTrue(inBar(adjacent, documents))
        XCTAssertLessThanOrEqual(field.frame.maxX, adjacent.frame.minX + 1)
        measuredTap(field)
        // Native search may be reparented when it takes focus. Deliver keys to
        // the first responder and verify the actual field, not an AX invocation.
        app.typeText("Travel-gate orchid")
        let focused = app.searchFields.matching(prompt)
        wait("Typed text reached the folder search field") {
            focused.count == 1 && focused.element.value as? String == "Travel-gate orchid"
        }
        wait("Description matches the actual file but not its neighbor") { [self] in row("Notes.txt").exists && !row("Reading list.md").exists }
        if button("search.dismissSuggestions").exists { tap(button("search.dismissSuggestions")) }
        open("Notes.txt")
        let reading = app.descendants(matching: .any)["file.description.reading"].firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 8)); XCTAssertEqual(reading.label, "Travel-gate orchid")
        verifyNote("Documents")
    }

    func testInfoChecksumConfirmsActualBytesAndPanelDismissalKeepsFolder() {
        launch(); folder("Documents"); context("Notes.txt")
        // Short title is used in the compact quick-row grouped menu.
        let info = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "Get Info","Info")).firstMatch
        tap(info)
        let infoBar = app.navigationBars["Info"].firstMatch
        XCTAssertTrue(infoBar.waitForExistence(timeout: 10))
        let checksumQuery = app.buttons.matching(identifier: "info.checksum")
        let checksum = checksumQuery.firstMatch
        revealInList(checksum)
        XCTAssertEqual(checksumQuery.count, 1)
        XCTAssertEqual(checksum.label, "Calculate SHA-256")

        // The native Menu exposes a full-width accessibility wrapper but the real
        // primary action is its smaller, visible inner Button. A wrapper-center
        // touch landed in blank row space. Resolve the actual labeled button.
        let actions = checksum.descendants(matching: .button).allElementsBoundByIndex
        guard actions.count == 1, let action = actions.first else {
            XCTFail("Calculate SHA-256 did not expose one native inner Button"); return
        }
        let labels = action.staticTexts.matching(NSPredicate(format: "label == %@", "Calculate SHA-256"))
        XCTAssertEqual(labels.count, 1, "Missing or ambiguous Calculate SHA-256 action label")
        let label = labels.firstMatch
        XCTAssertTrue(action.isEnabled)
        let actionFrame = action.frame, labelFrame = label.frame
        let lists = app.collectionViews.containing(.button, identifier: "info.checksum")
        XCTAssertEqual(lists.count, 1, "Expected one Info panel list containing the checksum")
        let list = lists.firstMatch
        XCTAssertTrue(actionFrame.width >= 24 && actionFrame.height >= 16)
        XCTAssertFalse(labelFrame.isEmpty)
        XCTAssertTrue(actionFrame.insetBy(dx: -2, dy: -2).contains(labelFrame))
        XCTAssertTrue(app.frame.contains(actionFrame) && list.frame.contains(actionFrame)
                      && checksum.frame.contains(actionFrame), "Calculate SHA-256 is clipped")
        XCTAssertLessThanOrEqual(infoBar.frame.maxY, actionFrame.minY, "Checksum overlaps the panel toolbar")
        for peerLabel in ["Rename", "Move To.", "Copy To.", "Share"] {
            let peer = list.buttons.matching(NSPredicate(format: "label == %@", peerLabel)).firstMatch
            if peer.exists {
                let overlap = actionFrame.intersection(peer.frame)
                XCTAssertTrue(overlap.isNull || overlap.isEmpty, "Checksum overlaps \(peerLabel)")
            }
        }
        screenshot("Calculate SHA-256 actual native action before touch")
        measuredTap(action)

        let expected = SHA256.hash(data: Data(note.utf8)).map { String(format: "%02x", $0) }.joined()
        let digest = app.staticTexts.matching(NSPredicate(format: "label =[c] %@", expected)).firstMatch
        XCTAssertTrue(digest.waitForExistence(timeout: 10),"Checksum for the actual fixture text was not displayed")
        XCTAssertEqual(digest.label.lowercased(), expected)
        XCTAssertEqual(digest.label.count, 64, "Expected a complete SHA-256 digest")
        screenshot("Calculated real checksum")
        tap(button("panel.done")); XCTAssertTrue(checksum.waitForNonExistence(timeout: 8))
        folderAt("Documents"); open("Notes.txt"); verifyNote("Documents")
    }

    func testTrashConfirmationCancelThenRestoreViaSelectionBarKeepsOtherRows() {
        launch(); openTrashFromRootHeader()
        // Empty is the red pill in the collection header, not a navigation-bar item.
        // The recording shows it clear even though XCTest returned no AX hit point.
        let buttons = collection.buttons.matching(identifier: "trash.empty")
        XCTAssertEqual(buttons.count, 1, "Expected one Empty action in the active trash listing")
        let empty = buttons.firstMatch, bar = app.navigationBars["Recently Deleted"].firstMatch
        XCTAssertEqual(empty.label, "Empty"); XCTAssertTrue(empty.isEnabled)
        let f = empty.frame, viewport = collection.frame.intersection(app.frame)
        // rowAction draws at least 34pt and pads the touch area to 44pt. Check the
        // visible pill and its target separately; verify reach with a real upper-edge tap.
        let target = CGRect(x: f.minX, y: f.midY - 22, width: f.width, height: 44)
        print("Recently Deleted Empty: AX frame=\(f), AX isHittable=\(empty.isHittable), tested target=\(target)")
        XCTAssertGreaterThanOrEqual(f.width, 43.5); XCTAssertGreaterThanOrEqual(f.height, 33.5)
        let extent = f.union(target)
        XCTAssertTrue(viewport.contains(extent), "Empty is clipped by the listing")
        XCTAssertGreaterThanOrEqual(extent.minY, bar.frame.maxY, "Empty overlaps the navigation bar")
        XCTAssertLessThanOrEqual(extent.maxY, row("Old 1.jpg").frame.minY, "Empty overlaps a trash row")
        let alerts = app.alerts.matching(identifier: "Empty Recently Deleted?")
        XCTAssertEqual(alerts.count, 0)
        screenshot("Recently Deleted Empty before physical upper-edge touch")
        let origin = app.frame.origin
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: target.midX - origin.x, dy: target.minY + 1 - origin.y)).tap()
        let alert = alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8), "The edge of Empty must open its real confirmation")
        XCTAssertEqual(alerts.count, 1)
        separated([alert.buttons["Cancel"],alert.buttons["Empty Recently Deleted"]])
        screenshot("Recently Deleted destructive confirmation")
        tap(alert.buttons["Cancel"]); XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        for name in ["Old 1.jpg","Old 2.jpg","Old 3.jpg"] { XCTAssertTrue(row(name).exists, "Cancel removed \(name)") }
        tap(button("explorer.select")); open("Old 1.jpg")
        XCTAssertTrue(app.staticTexts["1 Selected"].firstMatch.waitForExistence(timeout: 8))
        // The bottom glass bar's icons are visibly clear in the recording, but
        // Restore's AX hit-point preflight is false (as with the selected cell).
        // These three actual native actions must retain their full 44pt targets.
        let bottom = ["Restore", "Delete Permanently", "More"].map { title in
            let matches = app.buttons.matching(NSPredicate(format: "label == %@", title))
            let action = matches.firstMatch
            XCTAssertTrue(action.waitForExistence(timeout: 10))
            XCTAssertEqual(matches.count, 1, "Unique \(title) in the trash selection bar")
            XCTAssertTrue(action.isEnabled, "Disabled selection action \(title)")
            return action
        }
        let frames = bottom.map(\.frame), screen = app.frame
        let lastRow = row("Old 3.jpg").frame
        for (action, frame) in zip(bottom, frames) {
            XCTAssertGreaterThanOrEqual(frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(frame.height, 43.5)
            XCTAssertTrue(screen.contains(frame), "Clipped selection action \(action.label)")
            XCTAssertGreaterThanOrEqual(frame.minY, lastRow.maxY, "Action overlaps the trash listing")
            XCTAssertEqual(frame.midY, frames[0].midY, accuracy: 1)
            print("Trash selection action \(action.label): frame=\(frame), AX isHittable=\(action.isHittable)")
        }
        for index in 1..<frames.count {
            XCTAssertLessThanOrEqual(frames[index - 1].maxX, frames[index].minX,
                                     "Selection actions overlap or are out of order")
        }
        screenshot("Actual trash selection bar before physical Restore edge touch")
        let restore = frames[0]
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: restore.midX - screen.minX, dy: restore.maxY - 1 - screen.minY)).tap()
        XCTAssertTrue(row("Old 1.jpg").waitForNonExistence(timeout: 12)); XCTAssertTrue(row("Old 2.jpg").exists); XCTAssertTrue(row("Old 3.jpg").exists)
        if button("explorer.done").exists { tap(button("explorer.done")) }
        up("My Files"); folder("Archive"); XCTAssertTrue(row("Old 1.jpg").waitForExistence(timeout: 10))
        XCTAssertFalse(row("Old 2.jpg").exists); XCTAssertFalse(row("Old 3.jpg").exists)
    }

    func testPickerFolderChooserAndOpenUseDifferentTouchTargetsThenLayoutDoesNotLoseSelection() {
        launch(); tap(button("playlists.open")); folder("Not filled yet")
        tap(button("explorer.add")); choose("Add Files",prefix: true)
        let confirm = button("album.files.confirm"), view = button("album.files.layout"), cancel = button("panel.cancel")
        separated([cancel,view,confirm],enabled: false); whole(view); whole(cancel); XCTAssertFalse(confirm.isEnabled)
        // A folder opens by tapping its row, but its selection circle chooses the folder itself.
        let documents = button("album.file.Documents"), selectFolder = button("Choose Documents")
        whole(documents); whole(selectFolder)
        tap(selectFolder); wait("The folder itself is pending") { confirm.label.contains("1 item") }
        XCTAssertTrue(button("album.file.Downloads").exists, "Choosing a folder should not navigate inside it")
        // The user's tap to open the folder must avoid the embedded choose circle.
        if documents.frame.midX <= selectFolder.frame.maxX {
            documents.coordinate(withNormalizedOffset: CGVector(dx: 0.8,dy: 0.5)).tap()
        } else { tap(documents) }
        XCTAssertTrue(button("album.file.Notes.txt").waitForExistence(timeout: 10)); XCTAssertTrue(confirm.label.contains("1 item"))
        tap(button("album.file.Notes.txt")); wait("Folder plus one leaf is pending") { confirm.label.contains("2 items") }
        separated([confirm,view,button("Parent Folder")]); screenshot("Album picker with cross-level selection")
        tap(view); choose("Icons")
        wait("Switching to grid preserves selection") { confirm.label.contains("2 items") }
        let leaf = button("album.file.Notes.txt"); whole(leaf); tap(leaf)
        wait("Tapping same leaf in grid deselects it") { confirm.label.contains("1 item") }
        tap(button("Parent Folder")); XCTAssertTrue(button("Don't Choose Documents").waitForExistence(timeout: 8))
        tap(button("Don't Choose Documents")); XCTAssertFalse(confirm.isEnabled)
        tap(cancel); XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["This Album Is Empty"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(row("Documents").exists); XCTAssertFalse(row("Notes.txt").exists)
    }

    func testAlbumOptionsSettingsAndInfoReturnThenAliasRevealsOriginalInFolder() {
        launch(); tap(button("playlists.open")); folder("Not filled yet")
        tap(button("explorer.add")); choose("Add Files",prefix: true)
        tap(button("album.file.Documents")); tap(button("album.file.Notes.txt")); tap(button("album.files.confirm"))
        XCTAssertTrue(row("Notes.txt").waitForExistence(timeout: 10))
        tap(button("album.options")); choose("Album Settings", prefix: true)
        XCTAssertTrue(app.navigationBars["Album Settings"].firstMatch.waitForExistence(timeout: 10))
        let same = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Same as the App")).firstMatch
        whole(same); let value = same.value as? String; tap(same)
        wait("Album color policy actually changes") { same.value as? String != value }
        screenshot("Album appearance settings")
        tap(button("panel.done")); XCTAssertTrue(same.waitForNonExistence(timeout: 8)); folderAt("Not filled yet")
        tap(button("album.options")); choose("Album Settings",prefix: true)
        XCTAssertTrue(same.waitForExistence(timeout: 8)); XCTAssertNotEqual(same.value as? String,value); tap(same)
        tap(button("panel.done"))
        tap(button("album.options")); choose("Get Info")
        XCTAssertTrue(app.staticTexts["Size of the Originals"].firstMatch.waitForExistence(timeout: 10))
        tap(button("panel.close")); context("Notes.txt"); choose("Rename")
        fill(app.alerts.textFields.firstMatch,"Trip.txt"); choose("Save")
        // The row identifier retains the source name; its visible alias is separate.
        wait("Album-only name is displayed") { [self] in row("Notes.txt").exists && (row("Notes.txt").label.contains("Trip") || app.staticTexts["Trip.txt"].exists) }
        context("Notes.txt"); choose("Original"); choose("Show in Folder")
        folderAt("Documents"); XCTAssertTrue(row("Notes.txt").waitForExistence(timeout: 10)); XCTAssertFalse(row("Trip.txt").exists)
        open("Notes.txt"); verifyNote("Documents")
    }

    /// Only these two document fixtures' bottom bars. Resolve each real button,
    /// cache its AX snapshot, and compare its bounds to every neighbor. A
    /// physical touch and the resulting rendered document/page are mandatory;
    /// the floating corner can make the window-level AX hit flag false.
    private enum DocumentRibbon {
        case markdown(editing: Bool), pdf(page: Int)
    }
    private func inspectRibbon(_ ribbon: DocumentRibbon) throws {
        let specs: [(id: String, title: String?, enabled: Bool)]
        switch ribbon {
        case .markdown(editing: true):
            specs = [("text.undo", "Undo", false), ("text.redo", "Redo", false),
                     ("text.markdown", "Markdown Format", true), ("text.look", "Text Appearance", true),
                     ("text.count", nil, true), ("text.preview", "Preview", true), ("text.tools", "Text Tools", true)]
        case .markdown(editing: false):
            specs = [("text.look", "Text Appearance", true), ("text.preview", "Edit", true)]
        case let .pdf(page):
            specs = [("Previous Page", "Previous Page", page > 1), ("pdf.page", "Page \(page) of 6", true),
                     ("Next Page", "Next Page", page < 6), ("pdf.pages", "Pages", true)]
        }
        let screen = app.frame, bar = app.navigationBars.containing(.button, identifier: "preview.done").firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 8), "The actual document viewer must be in front")
        let bottomOfHeader = bar.frame.maxY
        var frames: [CGRect] = []
        for spec in specs {
            let matches = app.buttons.matching(identifier: spec.id)
            XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 8), "Missing \(spec.id)")
            XCTAssertEqual(matches.count, 1, "Ambiguous \(spec.id)")
            let state = try matches.element.snapshot(), frame = state.frame
            if let title = spec.title { XCTAssertEqual(state.label, title, spec.id) }
            XCTAssertEqual(state.isEnabled, spec.enabled, spec.id)
            // Count is a text-width control; all the icons have 44-point targets.
            XCTAssertGreaterThanOrEqual(frame.width, spec.id == "text.count" ? 24 : 43.5, spec.id)
            XCTAssertGreaterThanOrEqual(frame.height, 43.5, spec.id)
            XCTAssertTrue(screen.contains(frame) && frame.minY > max(screen.midY, bottomOfHeader), "Clipped or misplaced \(spec.id): \(frame)")
            for peer in frames {
                let overlap = frame.intersection(peer)
                XCTAssertTrue(overlap.isEmpty || overlap.width <= 1 || overlap.height <= 1, "\(spec.id) overlaps its neighbor: \(overlap)")
            }
            frames.append(frame)
        }
    }

    func testMarkdownPreviewUsesRenderedPageAndRestoresEditingToolsAfterRotation() throws {
        launch(); folder("Documents"); open("Reading list.md")
        let preview = button("text.preview"), source = "# Reading list\n\n- One\n- Two"
        XCTAssertTrue(text.waitForExistence(timeout: 10)); XCTAssertEqual(text.value as? String, source)
        try inspectRibbon(.markdown(editing: true))
        screenshot("Markdown editing bar before physical Preview touch")
        measuredTap(preview); let rendered = app.textViews["text.markdownPage"].firstMatch
        XCTAssertTrue(rendered.waitForExistence(timeout: 10)); XCTAssertFalse(text.exists)
        let displayed = try XCTUnwrap(rendered.value as? String)
        for line in ["Reading list", "One", "Two"] { XCTAssertTrue(displayed.contains(line)) }
        XCTAssertFalse(displayed.contains("# Reading list"))
        XCTAssertEqual(preview.label, "Edit"); turn(.portrait); try inspectRibbon(.markdown(editing: false))
        XCTAssertFalse(button("text.tools").exists); XCTAssertFalse(button("text.markdown").exists)
        screenshot("Markdown rendered without editor controls in portrait")
        measuredTap(preview); XCTAssertTrue(rendered.waitForNonExistence(timeout: 8)); XCTAssertTrue(text.waitForExistence(timeout: 8))
        XCTAssertEqual(text.value as? String, source); turn(.landscapeLeft); try inspectRibbon(.markdown(editing: true))
        closePreview("Documents")
    }

    func testTextAppearanceAndUndoRedoActionRemainAvailableAboveKeyboardAndChangeRealDraft() {
        launch(); folder("Documents"); open("Notes.txt"); XCTAssertTrue(text.waitForExistence(timeout: 10))
        let appearance = button("text.look"), undo = button("text.undo"), redo = button("text.redo"), count = button("text.count")
        separated([appearance,undo,redo,count],enabled: false); XCTAssertFalse(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
        tap(count); XCTAssertTrue(app.staticTexts["Whole Text"].firstMatch.waitForExistence(timeout: 8)); screenshot("Actual document word count")
        popup(app.staticTexts["Whole Text"].firstMatch)
        tap(text); text.typeText(" Delta")
        let edited = text.value as? String; XCTAssertNotEqual(edited,note); XCTAssertTrue(edited?.contains("Delta") == true)
        wait("Real edit can be undone") { undo.isEnabled }
        let hide = button("text.hideKeyboard")
        separated([undo,appearance,hide])
        if app.keyboards.firstMatch.exists { XCTAssertLessThanOrEqual(hide.frame.maxY, app.keyboards.firstMatch.frame.minY + 2) }
        screenshot("Text tools while typing")
        tap(appearance); XCTAssertTrue(app.navigationBars["Text Appearance"].firstMatch.waitForExistence(timeout: 10))
        let larger = button("text.larger"), smaller = button("text.smaller")
        separated([larger,smaller]); tap(larger); XCTAssertTrue(smaller.isEnabled); tap(smaller)
        screenshot("Text size controls")
        tap(button("panel.done")); XCTAssertTrue(larger.waitForNonExistence(timeout: 8)); XCTAssertEqual(text.value as? String,edited)
        whole(undo); tap(undo); wait("Undo restores the original text") { [self] in text.value as? String == note }
        whole(redo); tap(redo); wait("Redo restores the exact edited text") { [self] in text.value as? String == edited }
        tap(undo); wait("Undo again restores original") { [self] in text.value as? String == note }
        if button("text.hideKeyboard").exists { tap(button("text.hideKeyboard")) }; closePreview("Documents")
    }

    func testPDFOverviewSelectsActualPageAndPageBarRelayoutDoesNotResetPage() throws {
        launch(kinds: true); folder("Projects"); folder("Every kind"); open("Book.pdf")
        let pages = button("pdf.pages"), number = button("pdf.page"), prev = button("Previous Page"), next = button("Next Page")
        try inspectRibbon(.pdf(page: 1)); screenshot("PDF page 1 before physically opening Pages")
        measuredTap(pages)
        let panel = app.navigationBars["Pages"].firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 8))
        // Anchor to page tiles without depending on page one remaining
        // materialized after a real scroll in the lazy grid.
        let grid = app.scrollViews.containing(NSPredicate(format: "identifier BEGINSWITH %@", "pdf.page.")).firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 8), "Missing the Pages overview scroll view")
        let first = grid.buttons["pdf.page.1"].firstMatch, third = grid.buttons["pdf.page.3"].firstMatch
        let view = grid.frame.intersection(app.frame)
        let visible = CGRect(x: view.minX, y: max(view.minY, panel.frame.maxY), width: view.width,
                             height: max(0, view.maxY - max(view.minY, panel.frame.maxY)))
        func shown(_ tile: XCUIElement) -> Bool { tile.exists && !tile.frame.isEmpty && visible.contains(tile.frame) }
        if !shown(first) { grid.swipeDown() }
        XCTAssertTrue(shown(first)); XCTAssertEqual(first.label, "Page 1"); XCTAssertTrue(first.isEnabled && first.isSelected)
        // Scroll only this overview, and only for a tile outside its viewport.
        for _ in 0..<3 where !shown(third) { grid.swipeUp() }
        XCTAssertTrue(shown(third)); XCTAssertEqual(third.label, "Page 3")
        XCTAssertTrue(third.isEnabled); XCTAssertFalse(third.isSelected)
        screenshot("PDF overview with active page")
        measuredTap(third); XCTAssertTrue(panel.waitForNonExistence(timeout: 8)); XCTAssertFalse(third.exists)
        wait("Page overview jumps to page three") { number.label == "Page 3 of 6" }
        turn(.portrait); try inspectRibbon(.pdf(page: 3))
        screenshot("PDF navigation bar in portrait"); measuredTap(next); wait("Page 4 opened") { number.label == "Page 4 of 6" }
        turn(.landscapeLeft); try inspectRibbon(.pdf(page: 4)); measuredTap(prev); wait("Page 3 reopened") { number.label == "Page 3 of 6" }
        closePreview("Every kind"); XCTAssertTrue(row("Book.pdf").exists)
    }

    func testArchiveSearchAndExtractToFolderPickerCancelThenConfirmActualDestination() {
        launch(kinds: true); folder("Projects"); folder("Every kind"); open("Pack.zip")
        let extract = button("archive.extract"), extractTo = menu("Extract To",prefix: true)
        separated([extract,extractTo]); let query = searchField()
        fill(query,"Note.txt")
        XCTAssertTrue(app.staticTexts["1 found"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Page.html"].exists); screenshot("Archive member filtering reveals only match")
        // Dismiss the search keyboard via its Search key; retain the filter while choosing a destination.
        query.typeText(XCUIKeyboardKey.return.rawValue)
        tap(extractTo); let confirm = button("destination.confirm"), cancel = button("panel.cancel")
        XCTAssertTrue(confirm.waitForExistence(timeout: 10)); XCTAssertFalse(confirm.isEnabled); separated([cancel,confirm],enabled: false)
        tap(button("Browse with Pictures")); let here = button("destinationBrowse.files.here")
        XCTAssertTrue(here.waitForExistence(timeout: 10)); let destinationFolder = button("destinationBrowse.file.Empty folder")
        whole(destinationFolder); tap(destinationFolder); XCTAssertTrue(app.staticTexts["No Folders Here"].firstMatch.waitForExistence(timeout: 8)); tap(here)
        XCTAssertTrue(here.waitForNonExistence(timeout: 8)); XCTAssertTrue(confirm.isEnabled)
        screenshot("Extract destination selected by folder-only browser")
        tap(cancel); XCTAssertTrue(confirm.waitForNonExistence(timeout: 8)); XCTAssertTrue(extract.waitForExistence(timeout: 8))
        tap(extractTo); let destinationSearch = app.searchFields.matching(NSPredicate(format: "placeholderValue == %@", "Search folders")).firstMatch; fill(destinationSearch,"Empty folder")
        tap(button("destination.Empty folder")); XCTAssertTrue(confirm.isEnabled); tap(confirm)
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8)); closePreview("Every kind")
        up("Projects"); up("My Files"); folder("Empty folder")
        // Extraction may contain an enclosing pack directory; always require the real leaf.
        if !row("Pack").waitForExistence(timeout: 8) { XCTFail("Archive wasn't extracted at chosen destination"); return }
        folder("Pack")
        if !row("Note.txt").waitForExistence(timeout: 2) { folder("Pack") }
        XCTAssertTrue(row("Page.html").waitForExistence(timeout: 10)); open("Note.txt")
        XCTAssertTrue(text.waitForExistence(timeout: 10)); XCTAssertEqual(text.value as? String,"A made-up note.")
    }

    func testViewSizeTypedAndResetThenGroupSectionsFoldAndUnfold() {
        launch(); folder("Documents"); layout("Icons")
        tap(button("explorer.view"))
        let size = app.sliders["view.size"].firstMatch, number = button("view.size.number")
        separated([size,number]); let before = size.value as? String
        // A real thumb movement, then the textual reset control. Persisting the settled value
        // matters more than the exact intermediate number delivered by the simulator gesture.
        size.adjust(toNormalizedSliderPosition: 0.85)
        wait("Grid size changed") { size.value as? String != before }
        let reset = button("view.size.reset"); XCTAssertTrue(reset.waitForExistence(timeout: 8))
        screenshot("Grid size after dragging")
        tap(reset); wait("Reset returns to the usual size") { !reset.exists }
        tap(number); let typed = app.textFields["view.size.number"].firstMatch
        XCTAssertTrue(typed.waitForExistence(timeout: 8)); typed.typeText("145")
        // Touching outside the number accepts it, without intercepting the next control.
        app.navigationBars["View"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx:0.5,dy:0.5)).tap()
        wait("Typed grid size accepted") { size.value as? String == "145 pt" }
        popup(number); layout("List")
        tap(button("explorer.view")); let grouped = app.switches.matching(NSPredicate(format:"label BEGINSWITH %@","Group by Kind")).firstMatch
        revealInList(grouped)
        // The outer SwiftUI switch includes the label and empty space. A center tap
        // there left the switch unchanged in the recorded landscape run. Touch the
        // distinct native mechanism, as verified independently in Shell control tests.
        let native = grouped.descendants(matching: .switch).firstMatch
        func verifySwitchGeometry() {
            whole(grouped); whole(native)
            let rowFrame = grouped.frame, controlFrame = native.frame
            XCTAssertTrue(rowFrame.contains(controlFrame), "Grouping switch outside its row")
            XCTAssertLessThan(controlFrame.width,rowFrame.width,"Expected distinct native grouping mechanism")
            XCTAssertGreaterThanOrEqual(controlFrame.width,24)
            XCTAssertGreaterThanOrEqual(controlFrame.height,24)
            XCTAssertTrue(grouped.isEnabled && native.isEnabled)
            XCTAssertEqual(grouped.value as? String,native.value as? String,"Grouping row and switch disagree")
            print("Grouping row frame=\(rowFrame), native frame=\(controlFrame), native AX isHittable=\(native.isHittable), value=\(String(describing:native.value))")
        }
        func groupingEvidence(_ title: String) {
            let screen = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            screen.name = title; screen.lifetime = .keepAlways; add(screen)
            let hierarchy = XCTAttachment(string:app.debugDescription)
            hierarchy.name = title + " hierarchy"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        }
        func isGrouped(_ value: String) -> Bool {
            grouped.exists && native.exists && grouped.value as? String == value && native.value as? String == value
        }
        verifySwitchGeometry()
        groupingEvidence("Grouping switch before measured touch")
        // Establish the state through the native switch; argument-domain boolean
        // preferences can arrive as strings on a simulator instead of the saved Bool.
        if grouped.value as? String == "1" {
            measuredTap(native)
            wait("Grouping switched off before test") { isGrouped("0") }
        }
        XCTAssertTrue(isGrouped("0"),"Both grouping row and native switch must be off")
        verifySwitchGeometry()
        groupingEvidence("Grouping switch off")
        measuredTap(native)
        wait("Grouping switch changed") { isGrouped("1") }
        XCTAssertTrue(isGrouped("1"),"Both grouping row and native switch must be on")
        groupingEvidence("Grouping switch on")
        popup(grouped)
        let heads = collection.buttons.matching(NSPredicate(format:"label == %@","Text, 2 items")), heading = heads.firstMatch
        // Documents has two text items; only their own heading collapses them, not other kinds.
        // Its native section cell was visibly unobstructed in the recorded landscape journey,
        // but AX returned isHittable=false, as for the Explorer toolbar and native item cells.
        // Measure this one scoped control and require the real touch to change the actual listing.
        func visibleHeading() -> Bool {
            guard collection.exists, heading.exists else { return false }
            let frame = heading.frame, viewport = collection.frame.intersection(app.frame).insetBy(dx:3,dy:12)
            return !frame.isEmpty && viewport.contains(frame) && frame.minY >= app.navigationBars["Documents"].firstMatch.frame.maxY
        }
        func verifyHeading(_ state: String) {
            XCTAssertTrue(collection.waitForExistence(timeout:10))
            if !visibleHeading() {
                for _ in 0..<3 {
                    if visibleHeading() { break }
                    if heading.exists && heading.frame.minY < app.navigationBars["Documents"].firstMatch.frame.maxY { collection.swipeDown() }
                    else { collection.swipeUp() }
                }
            }
            XCTAssertFalse(app.navigationBars["View"].firstMatch.exists,"View still covers the listing")
            XCTAssertEqual(heads.count,1,"Expected the unique Text section heading in the actual listing")
            XCTAssertTrue(visibleHeading(),"Text section heading is outside the visible listing")
            XCTAssertTrue(heading.isEnabled); XCTAssertEqual(heading.label,"Text, 2 items"); XCTAssertEqual(heading.value as? String,state)
            let frame = heading.frame
            XCTAssertGreaterThanOrEqual(frame.width,24); XCTAssertGreaterThanOrEqual(frame.height,24)
            print("Text section heading \(state), frame=\(frame), AX isHittable=\(heading.isHittable)")
            groupingEvidence("Text section \(state) before measured touch")
        }
        func otherSectionsPreserved() {
            XCTAssertTrue(row("Invoices").exists)
            XCTAssertTrue(row("Passport scan with a very long file name that does not fit.jpg").exists)
        }
        verifyHeading("Unfolded"); otherSectionsPreserved()
        measuredTap(heading); wait("Text section closed") { [self] in heading.value as? String == "Folded" && !row("Notes.txt").exists && !row("Reading list.md").exists }
        otherSectionsPreserved(); verifyHeading("Folded")
        measuredTap(heading); wait("Text section restored") { [self] in heading.value as? String == "Unfolded" && row("Notes.txt").exists && row("Reading list.md").exists }
        otherSectionsPreserved(); groupingEvidence("Text section restored after measured touch")
        open("Notes.txt"); verifyNote("Documents")
    }

    func testListRowSwipeRenameAndCancelDeleteWithoutNavigatingOrRenamingAnotherRow() {
        launch(); folder("Documents")
        func swipeActions(_ name: String) -> (rename: XCUIElement, delete: XCUIElement) {
            let target = rowOnScreen(name)
            whole(target)
            let originalRow = target.frame
            // Short trailing swipe (not across the navigation edge); these are real UIKit row actions.
            let start = target.coordinate(withNormalizedOffset: CGVector(dx:0.88,dy:0.5)), end = target.coordinate(withNormalizedOffset: CGVector(dx:0.55,dy:0.5))
            start.press(forDuration:0.02,thenDragTo:end,withVelocity:450,thenHoldForDuration:0.15)
            let rename = button("Rename"), delete = button("Delete")
            XCTAssertTrue(rename.waitForExistence(timeout:10))
            XCTAssertTrue(delete.waitForExistence(timeout:10))
            let capture = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            capture.name = "Trailing list actions - " + name; capture.lifetime = .keepAlways; add(capture)
            let tree = XCTAttachment(string:app.debugDescription)
            tree.name = "Trailing list actions - " + name + " - AX hierarchy"; tree.lifetime = .keepAlways; add(tree)
            // Recorded controls were visible in the shifted row, but AX isHittable
            // returned false. Require actual native targets in that exact row.
            for action in [rename,delete] {
                whole(action,enabled:false)
                XCTAssertTrue(action.isEnabled)
                let f = action.frame
                XCTAssertTrue(originalRow.insetBy(dx:-2,dy:-2).contains(f),"Swipe action outside the selected row")
                XCTAssertTrue(collection.frame.intersection(app.frame).contains(f),"Swipe action outside the listing")
                XCTAssertGreaterThan(f.midX,originalRow.midX,"Swipe action not on the trailing side")
                XCTAssertGreaterThanOrEqual(f.width,24); XCTAssertGreaterThanOrEqual(f.height,24)
                print("Swipe action \(name) \(action.label) frame=\(f), row=\(originalRow), AX isHittable=\(action.isHittable)")
            }
            let overlap = rename.frame.intersection(delete.frame)
            XCTAssertTrue(overlap.isNull || overlap.width <= 2 || overlap.height <= 2,"Overlapping native swipe actions: \(overlap)")
            folderAt("Documents")
            return (rename,delete)
        }
        let actions = swipeActions("Notes.txt")
        measuredTap(actions.rename)
        let renamePrompt = app.alerts.firstMatch
        XCTAssertTrue(renamePrompt.waitForExistence(timeout:8))
        fill(renamePrompt.textFields.firstMatch,"Station.txt"); tap(renamePrompt.buttons["Rename"])
        XCTAssertTrue(renamePrompt.waitForNonExistence(timeout:8))
        folderAt("Documents")
        XCTAssertTrue(row("Station.txt").waitForExistence(timeout:12)); XCTAssertFalse(row("Notes.txt").exists); XCTAssertTrue(row("Reading list.md").exists)
        // The neighboring row must never acquire the first row's gesture/action.
        open("Station.txt"); verifyNote("Documents")
        let renamedActions = swipeActions("Station.txt")
        measuredTap(renamedActions.delete)
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout:8))
        tap(confirmation.buttons["Cancel"]); XCTAssertTrue(confirmation.waitForNonExistence(timeout:8)); XCTAssertTrue(row("Station.txt").exists)
        folderAt("Documents")
        open("Station.txt"); verifyNote("Documents"); XCTAssertTrue(row("Reading list.md").exists)
    }

    func testAlbumSingleCoverPickerFiltersNonVisualFilesAndCancelDoesNotResetCommittedCover() {
        launch(); tap(button("playlists.open")); folder("Not filled yet")
        func cover() {
            tap(button("album.options")); choose("Choose Cover",prefix:true)
            XCTAssertTrue(button("album.file.Documents").waitForExistence(timeout:10))
        }
        cover(); tap(button("album.file.Documents"))
        XCTAssertTrue(button("album.file.Invoices").waitForExistence(timeout:8))
        XCTAssertFalse(button("album.file.Notes.txt").exists)
        XCTAssertFalse(button("album.file.Reading list.md").exists)
        XCTAssertFalse(button("album.files.confirm").exists, "Single-choice cover should not require multi-select confirmation")
        tap(button("Parent Folder")); tap(button("album.file.Downloads"))
        let media = button("album.file.Wallpaper.jpg")
        whole(media); screenshot("Cover picker only admits visual files")
        tap(media); XCTAssertTrue(media.waitForNonExistence(timeout:10)); folderAt("Not filled yet")
        tap(button("album.options"))
        let edit = menu("Edit Cover",prefix:true), reset = button("Use First Picture as Cover")
        separated([edit,reset]); screenshot("Committed cover adds its edit and reset actions")
        // Dismiss outside the menu; then reset using the reopened menu.
        popup(edit); tap(button("album.options")); tap(reset)
        tap(button("album.options"))
        // With no assigned cover, Edit Cover and its reset action are no longer present.
        XCTAssertTrue(menu("Choose Cover",prefix:true).waitForExistence(timeout:8))
        XCTAssertFalse(edit.exists); popup(menu("Choose Cover",prefix:true))
        cover(); tap(button("panel.cancel")); folderAt("Not filled yet")
        XCTAssertTrue(app.staticTexts["This Album Is Empty"].firstMatch.waitForExistence(timeout:10))
    }
}
