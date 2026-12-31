import Foundation
import XCTest
@testable import FileManagerCore

/// User-facing navigation data, not network tests. Dates and inputs are deterministic.
final class ComprehensiveBrowserLibraryTests: XCTestCase {
    private let base = "http://127.0.0.1:8765/"
    private let start = Date(timeIntervalSince1970: 1_780_000_000)

    private func reopen<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testNestedBookmarkBreadcrumbFollowsMovedFolderThenFallsBackWhenDeleted() throws {
        var tree = BookmarkTree()
        let trips = try tree.addFolder(title: "Trips", in: nil)
        let year = try tree.addFolder(title: "This year", in: trips)
        let coast = try tree.addFolder(title: "Coast", in: year)
        let own = try tree.add(title: "Ferry", address: base + "ferry", in: coast, date: start)
        let other = try tree.add(title: "Ferry", address: base + "train", in: trips, date: start)
        let archive = try tree.addFolder(title: "Archive", in: nil)
        let breadcrumb = tree.currentFolderPath(previous: [trips, year, coast])
        try tree.move(year, to: archive)
        tree = try reopen(tree)
        let afterMove = tree.currentFolderPath(previous: breadcrumb)
        XCTAssertEqual(afterMove, [archive, year, coast])
        XCTAssertEqual(tree.listed(in: coast).map(\.id), [own])
        XCTAssertEqual(tree.listed(in: trips).map(\.id), [other])
        XCTAssertEqual(Set(tree.search("ferry").map(\.id)), [own, other])
        XCTAssertEqual(try tree.remove(coast), 2)
        tree = try reopen(tree)
        XCTAssertEqual(tree.currentFolderPath(previous: afterMove), [archive, year])
        XCTAssertEqual(tree.search("ferry").map(\.id), [other])
        XCTAssertEqual(tree.item(other)?.address, base + "train")
        XCTAssertNil(tree.consistencyProblem())
    }

    func testMoveMultipleBookmarksFromSearchKeepsDisplayedOrderAndUnrelatedCopies() throws {
        var tree = BookmarkTree()
        let a = try tree.addFolder(title: "Morning", in: nil)
        let b = try tree.addFolder(title: "Evening", in: nil)
        let target = try tree.addFolder(title: "Watch later", in: nil)
        let one = try tree.add(title: "Documentary A", address: base + "a", in: a)
        let two = try tree.add(title: "Documentary B", address: base + "b", in: b)
        let duplicate = try tree.add(title: "Home copy", address: base + "a", in: nil)
        let prior = try tree.add(title: "Earlier", address: base + "earlier", in: target)
        let later = try tree.add(title: "Later", address: base + "later", in: target)
        XCTAssertEqual(Set(tree.search("documentary").map(\.id)), [one, two])
        try tree.place([two, one], in: target, atListed: 1)
        try tree.update(two, title: "Late show")
        tree = try reopen(tree)
        XCTAssertEqual(tree.listed(in: target).map(\.id), [prior, two, one, later])
        XCTAssertTrue(tree.listed(in: a).isEmpty && tree.listed(in: b).isEmpty)
        XCTAssertEqual(tree.search("documentary").map(\.id), [one])
        XCTAssertEqual(tree.bookmarks(address: base + "a").count, 2)
        XCTAssertNil(tree.item(duplicate)?.parent)
        let before = tree
        XCTAssertThrowsError(try tree.place([two, target], in: target, atListed: 0))
        XCTAssertEqual(tree, before)
    }

    func testClearingTheLastHourAtTheBoundaryKeepsOtherProfileAndSavedBookmark() throws {
        let home = UUID(), work = UUID()
        var history = BrowsingHistory(), tree = BookmarkTree()
        let older = base + "old", cutoff = base + "at-cutoff", latest = base + "latest"
        let book = try tree.add(title: "Saved lunch", address: cutoff, in: nil)
        history.record(title: "Before cutoff", address: older, session: home, date: start.addingTimeInterval(-1))
        history.record(title: "Lunch", address: cutoff, session: home, date: start)
        history.record(title: "Same link at work", address: cutoff, session: work, date: start.addingTimeInterval(5))
        history.record(title: "New", address: latest, session: home, date: start.addingTimeInterval(9))
        history.remove(session: home, since: start)
        history = try reopen(history)
        XCTAssertEqual(history.search("", session: home).map(\.address), [older])
        XCTAssertEqual(history.search("work", session: work).map(\.address), [cutoff])
        let index = BrowserSuggestion.Index(tabs: [], bookmarks: tree.items, history: history.entries(session: home), session: home, now: start)
        XCTAssertEqual(index.rank("lunch").map(\.source), [.bookmark])
        XCTAssertEqual(tree.item(book)?.address, cutoff)
    }

    func testRepeatedHistoryChoiceMovesBetweenResultsWithoutChangingTheOtherProfile() throws {
        var history = BrowsingHistory()
        let local = UUID(), peer = UUID(), key = "harbour", a = base + "east", b = base + "west"
        for profile in [local, peer] {
            history.record(title: "Harbour East", address: a, session: profile, date: start)
            history.record(title: "Harbour West", address: b, session: profile, date: start.addingTimeInterval(4))
            XCTAssertTrue(history.choose(typed: key, address: a, session: profile))
        }
        XCTAssertTrue(history.choose(typed: "  HARBOUR ", address: b, session: local))
        history = try reopen(history)
        func first(_ profile: UUID) -> String? {
            BrowserSuggestion.Index(tabs: [], bookmarks: [], history: history.entries(session: profile), session: profile, now: start.addingTimeInterval(5)).rank(key).first?.address
        }
        XCTAssertEqual(first(local), b)
        XCTAssertEqual(first(peer), a)
        let chosen = try XCTUnwrap(history.entries(session: local).first { $0.address == b })
        history.remove(ids: [chosen.id])
        XCTAssertEqual(first(local), a)
        XCTAssertEqual(first(peer), a)
        XCTAssertEqual(history.entries(session: peer).count, 2)
    }

    func testSavedPageReadditionKeepsMidpointButRestartsFinishedPageAcrossReopen() throws {
        var shelf = ReadingShelf()
        let a = try shelf.add(address: base + "one", title: "One", date: start)
        let b = try shelf.add(address: base + "two", title: "Two", date: start.addingTimeInterval(1))
        XCTAssertTrue(shelf.stop(a.id, at: 0.45))
        XCTAssertTrue(shelf.stop(b.id, at: 1))
        shelf = try reopen(shelf)
        let again = try shelf.add(address: a.address, title: "One", date: start.addingTimeInterval(2))
        XCTAssertEqual(again.id, a.id)
        XCTAssertTrue(again.begun); XCTAssertEqual(again.position, 0.45, accuracy: 0.00001)
        let finished = try shelf.add(address: b.address, title: "Two", date: start.addingTimeInterval(3))
        XCTAssertEqual(finished.id, b.id); XCTAssertFalse(finished.read); XCTAssertEqual(finished.position, 0)
        XCTAssertEqual(shelf.entries.map(\.id), [b.id, a.id])
        let removed = shelf.remove([a.id, b.id])
        shelf = try reopen(shelf); shelf.restore(removed); shelf.restore(removed)
        XCTAssertEqual(shelf.entries.map(\.id), [b.id, a.id])
        XCTAssertEqual(shelf[a.id]?.position, again.position); XCTAssertEqual(shelf.unread, 2)
    }

    func testPopupRulePrecedenceAndRemovalSurviveRestartForEveryInsertionOrder() throws {
        // Pure preference lookup on synthetic addresses: no network is contacted.
        let source = try XCTUnwrap(URL(string: "https://news.example.test/edition"))
        let elsewhere = try XCTUnwrap(URL(string: "https://news.example.test/other"))
        let otherSite = try XCTUnwrap(URL(string: "https://other.test/edition"))
        let target = try XCTUnwrap(URL(string: "https://pages.example.test/story?day=1"))
        let tomorrow = try XCTUnwrap(URL(string: "https://pages.example.test/story?day=2#next"))
        let differentStory = try XCTUnwrap(URL(string: "https://pages.example.test/another"))
        let broad = try XCTUnwrap(PopupRule(decision: .block, openerScope: nil, destination: target, matchPath: false))
        let website = try XCTUnwrap(PopupRule(decision: .allow, openerScope: .site("example.test"), destination: target, matchPath: false))
        let page = try XCTUnwrap(PopupRule(decision: .block, openerScope: .page(host: "news.example.test", path: "/edition"), destination: target, matchPath: true))
        for order in [[broad, website, page], [broad, page, website], [website, broad, page], [website, page, broad], [page, broad, website], [page, website, broad]] {
            var book = PopupRuleBook()
            for rule in order { XCTAssertTrue(book.set(rule)) }
            book = try reopen(book)
            XCTAssertEqual(book.decision(opener: source, destination: tomorrow, sites: .minimal), .block)
            XCTAssertEqual(book.decision(opener: source, destination: differentStory, sites: .minimal), .allow)
            XCTAssertEqual(book.decision(opener: elsewhere, destination: tomorrow, sites: .minimal), .allow)
            XCTAssertEqual(book.decision(opener: otherSite, destination: tomorrow, sites: .minimal), .block)
            book.remove(page.id)
            XCTAssertEqual(book.decision(opener: source, destination: tomorrow, sites: .minimal), .allow)
            book.remove(website.id); book = try reopen(book)
            XCTAssertEqual(book.decision(opener: source, destination: tomorrow, sites: .minimal), .block)
            book.remove(broad.id)
            XCTAssertNil(book.decision(opener: source, destination: tomorrow, sites: .minimal))
        }
    }
}
