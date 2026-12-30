import Foundation
import XCTest
@testable import FileManagerCore

/// Exercise the durable and geometry parts of the same shell journeys that run in the app target.
/// Every record and all file contents in this suite are made for the individual example.
final class ComprehensiveShellRecoveryTests: XCTestCase {
    private func tempBook(_ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("shell-tests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try body(dir.appendingPathComponent("windows.json"))
    }

    func testReattachingAWindowUnderANewSessionDoesNotResurrectTheOldSceneAfterRestart() throws {
        try tempBook { url in
            let owner = UUID(), other = UUID()
            let place = WindowPlace(folder: "Documents/Trip", document: "Documents/Trip/itinerary.txt", browsing: true)
            let album = WindowPlace(kind: .albums, album: UUID())
            var before = WindowBook()
            before.note(.init(session: "scene-before", window: owner, place: place, leads: true))
            before.note(.init(session: "other", window: other, place: album, leads: false))
            try before.write(url)
            var resumed = WindowBook.read(url)
            XCTAssertTrue(resumed.note(.init(session: "reattached", window: owner, place: place, leads: true)))
            XCTAssertFalse(resumed.forget("scene-before"), "a late close for the old scene is not the new attachment")
            try resumed.write(url)
            let cold = WindowBook.read(url)
            XCTAssertNil(cold["scene-before"])
            XCTAssertEqual(cold["reattached"]?.place, place)
            XCTAssertEqual(cold["other"]?.place, album)
            XCTAssertEqual(cold.records.filter(\.leads).map(\.window), [owner])
            XCTAssertEqual(Set(cold.records.map(\.window)), [owner, other])
        }
    }

    func testLimitKeepsRecentlyChangedWindowAndPruningIsDurableAndIdempotent() throws {
        try tempBook { url in
            var book = WindowBook()
            let records = (0...WindowBook.limit).map { n in
                WindowRecord(session: "scene-\(n)", window: UUID(), place: .init(folder: "Folder \(n)"), leads: n == 0)
            }
            for row in records.dropLast() { book.note(row) }
            var usedAgain = records[0]
            usedAgain.place = .init(kind: .trash, browsing: true)
            book.note(usedAgain)
            let new = try XCTUnwrap(records.last)
            book.note(new)
            XCTAssertEqual(book.records.count, WindowBook.limit)
            XCTAssertNil(book["scene-1"])
            XCTAssertEqual(book["scene-0"], usedAgain)
            XCTAssertEqual(book[new.session], new)
            let alive: Set<String> = ["scene-0", new.session]
            XCTAssertTrue(book.keep(alive))
            XCTAssertFalse(book.keep(alive))
            try book.write(url)
            XCTAssertEqual(Set(WindowBook.read(url).records.map(\.window)), [usedAgain.window, new.window])
            XCTAssertTrue(book.keep([]))
            try book.write(url)
            try book.write(url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertTrue(WindowBook.read(url).records.isEmpty)
        }
    }

    func testDamagedOneSceneRestoresUsableSiblingsAndSanitizesOnlyTheInvalidLocation() throws {
        try tempBook { url in
            let goodID = UUID(), badPathID = UUID()
            let text = """
            {"records":[{"session":"bad-shape","window":false},
             {"session":"keep","window":"\(goodID.uuidString)","leads":true,"place":{"kind":"files","folder":"Documents/Résumé","document":"Documents/Résumé/n.txt","browsing":true}},
             {"session":"bad-path","window":"\(badPathID.uuidString)","leads":false,"place":{"kind":"files","folder":"../Outside","document":"/absolute/document","browsing":false}}]}
            """
            try Data(text.utf8).write(to: url)
            var book = WindowBook.read(url)
            XCTAssertEqual(book.records.count, 2)
            XCTAssertEqual(book["keep"]?.place, WindowPlace(folder: "Documents/Résumé", document: "Documents/Résumé/n.txt", browsing: true))
            XCTAssertEqual(book["bad-path"]?.place, WindowPlace())
            XCTAssertNil(book["bad-shape"])
            XCTAssertTrue(book.forget("bad-path"))
            try book.write(url)
            XCTAssertEqual(WindowBook.read(url), book)
            XCTAssertEqual(book.records.map(\.window), [goodID])
        }
    }

    func testSplitFocusAndUserChosenWidthsSurviveRepeatedRotationSwapsAndEncoding() throws {
        for first in [ScreenSplit.Screen.files, .browser] {
            for used in [ScreenSplit.Screen.files, .browser] {
                var split = ScreenSplit(leading: first, used: used)
                split.setShare(0.61, in: 1200)
                let wanted = split.width(of: first, in: 1200)
                let stored = try JSONEncoder().encode(split)
                for width: Double in [1200, 834, 680, 679, 498, 812.5, 1024, 1200] {
                    // Layout while rotating is read-only; a temporary half must not overwrite the saved share.
                    let whole = split.width(of: .files, in: width) + split.width(of: .browser, in: width)
                    XCTAssertEqual(whole, width, accuracy: 0.0001)
                    XCTAssertEqual(split.used, used)
                    if ScreenSplit.fits(width) {
                        for screen in [ScreenSplit.Screen.files, .browser] {
                            XCTAssertGreaterThanOrEqual(split.width(of: screen, in: width), ScreenSplit.least)
                        }
                    }
                }
                XCTAssertEqual(split.width(of: first, in: 1200), wanted)
                split.swap()
                XCTAssertEqual(split.leading, first.other)
                XCTAssertEqual(split.width(of: first, in: 1200), wanted, accuracy: 1)
                XCTAssertEqual(split.used, used, "swapping sides must not steal keyboard focus")
                split.swap()
                let cold = try JSONDecoder().decode(ScreenSplit.self, from: stored)
                XCTAssertEqual(split.leading, cold.leading)
                XCTAssertEqual(split.share, cold.share, accuracy: 0.000001)
                XCTAssertEqual(split.used, cold.used)
            }
        }
    }

    func testDividerBoundariesCloseOnlyTheIntendedSideAcrossSizesAndActivePanes() {
        for width: Double in [680, 834, 1024, 1366] {
            for first in [ScreenSplit.Screen.files, .browser] {
                let split = ScreenSplit(leading: first, share: 0.41, used: first.other)
                let edge = ScreenSplit.closing
                XCTAssertEqual(split.divided(at: edge - 0.25, in: width).closes, first)
                XCTAssertNil(split.divided(at: edge, in: width).closes)
                XCTAssertNil(split.divided(at: width - edge, in: width).closes)
                XCTAssertEqual(split.divided(at: width - edge + 0.25, in: width).closes, first.other)
                let center = split.divided(at: width / 2, in: width)
                XCTAssertNil(center.closes)
                XCTAssertEqual(center.share, 0.5, accuracy: 0.000001)
                for value in [Double.nan, .infinity, -.infinity] {
                    let stale = split.divided(at: value, in: width)
                    XCTAssertNil(stale.closes)
                    XCTAssertEqual(stale.share, split.share)
                }
            }
        }
    }

    func testDockAndWindowOriginMoveBothCornersTogetherInLTRAndRTLAfterRotation() {
        var places = CornerPlaces()
        for width: Double in [1170, 810, 1024] {
            places.fit(width: width, top: 24)
            places.measured(leading: 40, trailing: 40, middle: 51, width: width)
            places.measured(leading: 78, trailing: 72, middle: 60, width: width + 30) // stale bar from before rotation
            let region = CornerPlaces.Area(x: 80, y: 180, width: width - 220)
            for rtl in [false, true] {
                let l = places.centre(leading: true, x: 120, y: 70, width: width, area: region, rightToLeft: rtl)
                let r = places.centre(leading: false, x: 120, y: 70, width: width, area: region, rightToLeft: rtl)
                XCTAssertEqual(min(l.x, r.x), 120 + region.x + 40)
                XCTAssertEqual(max(l.x, r.x), 120 + region.x + region.width - 40)
                XCTAssertEqual(l.x > r.x, rtl)
                XCTAssertEqual(l.y, 70 + region.y + 27)
                XCTAssertEqual(r.y, l.y)
            }
            XCTAssertEqual(places.centre(leading: true, x: 120, y: 70, width: width).y, 70 + 51, "undocking must restore the normal bar")
        }
    }
}
