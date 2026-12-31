import XCTest
@testable import FileManagerCore

final class WindowTests: XCTestCase {
    // MARK: What is stored for a window

    func testARecordHoldsOnlyAPublicPlace() throws {
        let place = WindowPlace(kind: .files, folder: "Projects/2026", document: "Projects/2026/note.txt", browsing: true)
        var book = WindowBook()
        XCTAssertTrue(book.note(WindowRecord(session: "A", window: UUID(), place: place, leads: true)))
        let text = String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
        XCTAssertFalse(text.lowercased().contains("private")); XCTAssertFalse(text.lowercased().contains("vault"))
        XCTAssertEqual(try JSONDecoder().decode(WindowBook.self, from: Data(text.utf8)), book)
        XCTAssertFalse(book.note(book.records[0]), "nothing changed, nothing to write")
    }
    func testPathsFromTheFileAreChecked() {
        XCTAssertEqual(WindowPlace(folder: "../Private/Index").checked.folder, "")
        XCTAssertNil(WindowPlace(folder: "Projects", document: "/etc/passwd").checked.document)
        XCTAssertEqual(WindowPlace(kind: .trash, folder: "Projects").folder, "")
    }
    func testBookKeepsWhatItCanReadAndForgetsClosedWindows() throws {
        let window = UUID()
        let json = """
        {"records":[{"session":"bad"},{"session":"A","window":"\(window.uuidString)","leads":true,"place":{"kind":"files","folder":"Music","browsing":false}},7]}
        """
        var book = try JSONDecoder().decode(WindowBook.self, from: Data(json.utf8))
        XCTAssertEqual(book.records.map(\.session), ["A"]); XCTAssertEqual(book["A"]?.place.folder, "Music")
        book.note(WindowRecord(session: "B", window: UUID(), place: WindowPlace(), leads: true))
        XCTAssertEqual(book.records.filter(\.leads).map(\.session), ["B"], "one window leads")
        XCTAssertTrue(book.keep(["B"])); XCTAssertNil(book["A"]); XCTAssertFalse(book.forget("A"))
        for index in 0..<60 { book.note(WindowRecord(session: "\(index)", window: UUID(), place: WindowPlace(), leads: false)) }
        XCTAssertEqual(book.records.count, WindowBook.limit)
        XCTAssertFalse(WindowBook.remembers(windows: 1)); XCTAssertTrue(WindowBook.remembers(windows: 2))
    }
    func testRejectedDuplicateWindowDoesNotConsumeAnUnrelatedSession() throws {
        let a = UUID(), b = UUID()
        let records = [WindowRecord(session: "A", window: a, place: WindowPlace(folder: "Old A"), leads: false),
                       WindowRecord(session: "A", window: b, place: WindowPlace(folder: "Damaged"), leads: false),
                       WindowRecord(session: "B", window: b, place: WindowPlace(folder: "B"), leads: true)]
        let book = try JSONDecoder().decode(WindowBook.self, from: JSONEncoder().encode(["records": records]))
        XCTAssertEqual(book.records.map(\.window), [a, b])
        XCTAssertEqual(book["A"]?.place.folder, "Old A")
    }
    func testBookOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(WindowBook.read(url), WindowBook())
        try Data("nonsense".utf8).write(to: url); XCTAssertEqual(WindowBook.read(url), WindowBook())
        var book = WindowBook(); book.note(WindowRecord(session: "A", window: UUID(), place: WindowPlace(folder: "Pictures"), leads: false))
        try book.write(url); XCTAssertEqual(WindowBook.read(url), book)
    }

    // MARK: Leaving the app and locking

    func testOneWindowAwayIsNotLeaving() {
        let a = UUID(), b = UUID(); var presence = WindowPresence()
        XCTAssertFalse(presence.left)
        presence.set(.active, for: a); presence.set(.background, for: a); XCTAssertTrue(presence.left, "a single window")
        presence.set(.active, for: b); XCTAssertFalse(presence.left)
        presence.set(.inactive, for: b); XCTAssertFalse(presence.left)
        presence.set(.background, for: b); XCTAssertTrue(presence.left)
        presence.set(.active, for: b); presence.remove(b); XCTAssertTrue(presence.left)
    }
    func testLockTakesEveryPrivateWindow() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let windows: [UUID: WindowRealm] = [a: .private, b: .private, c: .public, d: .asking]
        XCTAssertEqual(LibraryLock.decide(windows, .lock), .init(windows: [a, b, d], library: true))
        // Covered only.
        XCTAssertEqual(LibraryLock.decide(windows, .hidden(a)), .init(windows: [], library: false))
        XCTAssertEqual(LibraryLock.decide(windows, .hidden(c)), .init(windows: [], library: false))
        // A passcode screen nobody looks at goes; the open library stays.
        XCTAssertEqual(LibraryLock.decide(windows, .hidden(d)), .init(windows: [d], library: false))
        XCTAssertEqual(LibraryLock.decide([c: .public, d: .asking], .hidden(d)), .init(windows: [d], library: true))
        // Closing one of two, and the last one.
        XCTAssertEqual(LibraryLock.decide(windows, .closed(b)), .init(windows: [b], library: false))
        XCTAssertEqual(LibraryLock.decide([a: .private, c: .public], .closed(a)), .init(windows: [a], library: true))
        XCTAssertEqual(LibraryLock.decide([a: .private, c: .public], .closed(c)), .init(windows: [], library: false))
    }
    func testNoReasonEverLeavesAnUnseenLibraryOpen() {
        let realms: [WindowRealm] = [.public, .private, .asking]
        for x in realms { for y in realms { for z in realms {
            let ids = [UUID(), UUID(), UUID()], windows = Dictionary(uniqueKeysWithValues: zip(ids, [x, y, z]))
            for id in ids {
                let after = LibraryLock.decide(windows, .closed(id))
                let left = windows.filter { $0.key != id && !after.windows.contains($0.key) && $0.value == .private }
                if windows.values.contains(.private) { XCTAssertEqual(left.isEmpty, after.library || windows.filter { $0.key != id && $0.value == .private }.isEmpty) }
                if after.library { XCTAssertFalse(windows.contains { $0.value == .private && !after.windows.contains($0.key) }) }
            }
            let locked = LibraryLock.decide(windows, .lock)
            XCTAssertEqual(locked.windows, Set(windows.filter { $0.value != .public }.keys))
        } } }
    }

    // MARK: From window to window

    func testPrivateFilesLeaveOnlyByTheirOwnWindow() {
        typealias H = WindowHandover
        XCTAssertEqual(H.decide(rows: .files, secret: true, from: true, to: false, place: .folder), .source)
        XCTAssertEqual(H.decide(rows: .files, secret: false, from: true, to: false, place: .folder), .here, "public files seen through the library")
        XCTAssertEqual(H.decide(rows: .files, secret: false, from: false, to: true, place: .folder), .here)
        for place in [H.Place.album, .trash] { XCTAssertEqual(H.decide(rows: .files, secret: true, from: true, to: false, place: place), .refuse) }
        for rows in [H.Rows.albums, .albumItems] {
            XCTAssertEqual(H.decide(rows: rows, secret: true, from: true, to: false, place: .folder), .refuse)
            XCTAssertEqual(H.decide(rows: rows, secret: false, from: false, to: true, place: .album), .refuse)
            XCTAssertEqual(H.decide(rows: rows, secret: true, from: true, to: true, place: .album), .here)
        }
    }

    // MARK: Tabs

    private struct Tab: Equatable { var id = UUID(), blank = false; var window: UUID? }
    private func merged(_ lead: [Tab], _ others: [(window: UUID, tabs: [Tab])]) -> [Tab] {
        WindowTabs.merged(leading: lead, others: others, id: \.id, blank: \.blank) { var tab = $0; tab.window = $1; return tab }
    }
    func testSavedTabsHoldEveryWindowOnce() {
        let w = UUID(), shared = Tab(), lead = [Tab(blank: true), shared], other = [Tab(), Tab(blank: true), shared]
        let all = merged(lead, [(w, other)])
        XCTAssertEqual(all.map(\.id), [lead[0].id, shared.id, other[0].id], "none twice, empty ones of other windows left out")
        XCTAssertEqual(all.map(\.window), [nil, nil, w])
    }
    func testTabsReturnToTheirWindowsAfterARestart() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let windows = (0..<Int.random(in: 1...4, using: &random)).map { _ in UUID() }
            let lead = (0..<Int.random(in: 1...6, using: &random)).map { _ in Tab() }
            let others = windows.map { window in (window: window, tabs: (0..<Int.random(in: 0...5, using: &random)).map { _ in Tab() }) }
            var rest = merged(lead, others)
            let total = rest.count
            for other in others.shuffled(using: &random) {
                let split = WindowTabs.claimed(rest, by: other.window, shown: lead[0].id, id: \.id, owner: \.window)
                XCTAssertEqual(split.taken.map(\.id), other.tabs.map(\.id)); rest = split.kept
            }
            XCTAssertEqual(rest.map(\.id), lead.map(\.id)); XCTAssertEqual(total, lead.count + others.reduce(0) { $0 + $1.tabs.count })
        }
    }
    func testTheTabOnScreenIsNotTakenAway() {
        let w = UUID(), tabs = [Tab(window: w), Tab(window: w), Tab()]
        let split = WindowTabs.claimed(tabs, by: w, shown: tabs[0].id, id: \.id, owner: \.window)
        XCTAssertEqual(split.taken, [tabs[1]]); XCTAssertEqual(split.kept, [tabs[0], tabs[2]])
    }

    // MARK: Corners

    func testCornersFollowTheWindowAtOnce() {
        var places = CornerPlaces()
        places.fit(width: 1210, top: 32)
        XCTAssertEqual([places.leading, places.trailing, places.middle], [38, 38, 59])
        places.measured(leading: 40.2, trailing: 40, middle: 57, width: 1210)
        XCTAssertEqual([places.leading, places.trailing, places.middle], [40, 40, 57])
        // Turned with a player open: no bar says anything, and the place is right all the same.
        places.fit(width: 834, top: 32)
        let lock = places.centre(leading: false, x: 0, y: 0, width: 834), button = places.centre(leading: true, x: 0, y: 0, width: 834)
        XCTAssertEqual([button.x, button.y, lock.x, lock.y], [40, 57, 794, 57])
        // A bar still laid out for the old width says nothing, nor one on its way or for the app switcher.
        places.measured(leading: 60, trailing: 60, middle: 57, width: 1210)
        places.measured(leading: 60, trailing: 60, middle: 100, width: 834)
        XCTAssertEqual([places.leading, places.middle], [40, 57])
        // Without the clock both move up with everything else; LiveContainer's window need not begin at zero.
        places.fit(width: 834, top: 0)
        let moved = places.centre(leading: true, x: 100, y: 50, width: 834)
        XCTAssertEqual([moved.x, moved.y], [140, 75])
    }
    func testCornersStandBesideTheWindowsOwnControls() {
        var places = CornerPlaces()
        places.fit(width: 700, top: 10, leading: 72, trailing: 20)
        XCTAssertEqual([places.leading, places.trailing], [110, 38], "rounded corners are no controls")
        places.measured(leading: 104, trailing: nil, middle: 37, width: 700)
        XCTAssertEqual(places.leading, 104)
        places.fit(width: 1210, top: 32)
        XCTAssertEqual(places.leading, 32, "the full screen has no controls")
        places.measured(leading: 38, trailing: 38, middle: 59, width: 1210); XCTAssertEqual(places.leading, 38)
        // Controls nobody tells of, only a bar: forgotten with that size.
        places.fit(width: 600, top: 10); places.measured(leading: 120, trailing: nil, middle: 37, width: 600)
        XCTAssertEqual(places.leading, 120); places.fit(width: 1210, top: 32); XCTAssertEqual(places.leading, 38)
    }
    func testCornersStandBesideDockedPictures() {
        var places = CornerPlaces()
        places.fit(width: 1210, top: 32)
        func spots(_ x: Double, _ y: Double, _ width: Double, mirrored: Bool = false) -> [Double] {
            let spots = places.spots(in: .init(x: x, y: y, width: width), rightToLeft: mirrored); return [spots.leading, spots.trailing, spots.middle]
        }
        XCTAssertEqual(spots(0, 32, 1210), [38, 38, 59])
        XCTAssertEqual(spots(400, 32, 810), [438, 38, 59], "docked at the left")
        XCTAssertEqual(spots(0, 32, 810), [38, 438, 59], "docked at the right")
        XCTAssertEqual(spots(0, 332, 1210), [38, 38, 359], "docked at the top")
        XCTAssertEqual(spots(400, 32, 810, mirrored: true), [38, 438, 59])
        let lock = places.centre(leading: false, x: 0, y: 0, width: 1210, area: .init(x: 0, y: 32, width: 810))
        XCTAssertEqual([lock.x, lock.y], [772, 59])
    }
    func testBackNeverMovesTheCorners() {
        var places = CornerPlaces()
        places.fit(width: 1024, top: 24)
        places.measured(leading: 38, trailing: 38, middle: 51, width: 1024)
        places.measured(leading: 90, trailing: 60, middle: 51, width: 1024)
        XCTAssertEqual([places.leading, places.trailing], [38, 38])
        places.measured(leading: 32, trailing: 32, middle: 51, width: 1024)
        XCTAssertEqual([places.leading, places.trailing], [38, 38], "returning to Files keeps the same physical targets")
        let mirrored = places.centre(leading: true, x: 0, y: 0, width: 1024, rightToLeft: true)
        XCTAssertEqual(mirrored.x, 986)
    }
}
