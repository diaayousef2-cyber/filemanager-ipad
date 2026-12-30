import XCTest
@testable import FileManagerCore

/// Which tabs count as opened from the page a tab shows, and where the next one goes.
final class BrowserTabLivesTests: XCTestCase {
    /// A tab with its history, driven the way WebKit changes it.
    private struct Tab {
        var pages: [Int], at = 0, lives = BrowserTabLives()
        init(_ page: Int) { pages = [page] }
        private mutating func change(to next: [Int], at place: Int, arrived: Bool = true) {
            let before = pages
            pages = next; at = place
            lives.look(next, at: place, before: before, arrived: arrived)
        }
        /// `limit`: a full history drops its first page.
        mutating func load(_ page: Int, limit: Int = 100, arrived: Bool = true) {
            let next = Array((pages.prefix(at + 1) + [page]).suffix(limit))
            change(to: next, at: next.count - 1, arrived: arrived)
        }
        mutating func type(_ page: Int, limit: Int = 100) { lives.sent(from: at); load(page, limit: limit) }
        mutating func go(_ steps: Int) { change(to: pages, at: at + steps) }
        mutating func replace(_ page: Int) { var next = pages; next[at] = page; change(to: next, at: at) }
    }

    func testEachAddressByHandBeginsALifeAndBackLeadsToTheEarlierOnes() {
        var tab = Tab(1)
        tab.load(2); XCTAssertEqual(tab.lives.current, 0, "a link is no new life"); XCTAssertEqual(tab.lives, { var same = BrowserTabLives(); same.look([1, 2], at: 1, before: [1], arrived: true); return same }())
        tab.type(3); XCTAssertEqual(tab.lives.current, 1)
        tab.load(4); tab.replace(5); XCTAssertEqual(tab.lives.current, 1, "links and redirects go on with it")
        tab.type(6); XCTAssertEqual(tab.lives.current, 2)
        tab.go(-1); XCTAssertEqual(tab.lives.current, 1); tab.go(-1); XCTAssertEqual(tab.lives.current, 1); tab.go(-1); XCTAssertEqual(tab.lives.current, 0)
        tab.go(3); XCTAssertEqual(tab.lives.current, 2, "Forward over several pages")
        tab.go(-3); tab.load(7); XCTAssertEqual(tab.lives.current, 0, "a link from there: what lay ahead is gone")
        tab.type(8); XCTAssertEqual(tab.lives.current, 3, "and its number never comes back")
        tab.replace(9); XCTAssertEqual(tab.lives.current, 3, "a page that puts another in its place")
    }
    func testUntilThePageIsThere() {
        var lives = BrowserTabLives()
        lives.sent(from: 0); XCTAssertEqual(lives.current, 1, "at once"); XCTAssertTrue(lives.underway)
        lives.look([1, 2], at: 1, before: [1], arrived: false); XCTAssertEqual(lives.current, 1, "the old page changing its address does not end the way")
        lives.stayed(); XCTAssertEqual(lives.current, 0, "stopped: the old page is still there")
        lives.sent(from: 1); lives.look([1, 2], at: 1, before: [1, 2], arrived: true); XCTAssertEqual(lives.current, 0, "the same address again is a reload")
        lives.sent(from: 1); lives.sent(from: 1); lives.look([1, 2, 3], at: 2, before: [1, 2], arrived: true); XCTAssertEqual(lives.current, 4, "the last one counts")
    }
    func testAFullHistoryKeepsTheLivesInTheirPlaces() {
        var tab = Tab(1)
        tab.load(2, limit: 4); tab.type(3, limit: 4); tab.load(4, limit: 4); tab.load(5, limit: 4)
        XCTAssertEqual(tab.pages, [2, 3, 4, 5]); XCTAssertEqual(tab.lives.current, 1)
        tab.go(-3); XCTAssertEqual(tab.lives.current, 0); tab.go(1); XCTAssertEqual(tab.lives.current, 1); tab.go(2)
        tab.load(6, limit: 4); tab.load(7, limit: 4); tab.go(-3); XCTAssertEqual(tab.pages[0], 4); XCTAssertEqual(tab.lives.current, 1, "its first page is gone, the life is not")
    }
    func testASleepingTabWakes() {
        var tab = Tab(1)
        tab.type(2); tab.type(3); tab.go(-1)
        // With its history: all of it.
        tab.lives.woke(at: 1); XCTAssertEqual(tab.lives.current, 1)
        tab.go(1); XCTAssertEqual(tab.lives.current, 2); tab.go(-2); XCTAssertEqual(tab.lives.current, 0)
        // Without: the life it is in goes on, and new ones are new.
        tab.go(1); var alone = Tab(2); alone.lives = tab.lives; alone.lives.woke(at: nil)
        XCTAssertEqual(alone.lives.current, 1); alone.lives.look([2], at: 0, before: [], arrived: true); XCTAssertEqual(alone.lives.current, 1)
        alone.load(8); XCTAssertEqual(alone.lives.current, 1); alone.type(9); XCTAssertEqual(alone.lives.current, 3); alone.go(-2); XCTAssertEqual(alone.lives.current, 1)
        // Another place in the history than it had.
        tab.lives.woke(at: 4); XCTAssertEqual(tab.lives.current, 1); XCTAssertEqual(tab.lives.page, 4)
        // Put to sleep while a page was on its way.
        tab.lives.sent(from: 4); var under = tab.lives; XCTAssertEqual(under.current, 3); under.woke(at: nil); XCTAssertEqual(under.current, 3); XCTAssertFalse(under.underway)
    }

    func testEachLifeHasItsOwnGroup() {
        // Page 1 opened 2 and 3; sent elsewhere, then 4 and 5.
        var order = [1, 2, 3, 9], links = [2: BrowserTabLink(1), 3: BrowserTabLink(1)]
        func place(_ life: Int) -> Int { BrowserTabChain.place(openedFrom: 1, life: life, order: order, links: links, pinned: 0) }
        XCTAssertEqual(place(1), 1, "right beside it"); order.insert(4, at: 1); links[4] = BrowserTabLink(1, life: 1)
        XCTAssertEqual(place(1), 2); order.insert(5, at: 2); links[5] = BrowserTabLink(1, life: 1)
        links[6] = BrowserTabLink(4); order.insert(6, at: 2)
        XCTAssertEqual(order, [1, 4, 6, 5, 2, 3, 9])
        XCTAssertEqual(place(0), 6, "back on the first page, behind its own"); XCTAssertEqual(place(1), 4); XCTAssertEqual(place(2), 1)
        // Closing goes on in the same group, then to the page they came from, never into the other group.
        func next(_ id: Int) -> Int? { BrowserTabChain.successor(of: id, closing: [id], order: order, links: links) }
        XCTAssertEqual(next(2), 3); XCTAssertEqual(next(5), 1); XCTAssertEqual(next(3), 1); XCTAssertEqual(next(6), 4)
    }
    func testWhatAClosedTabOpenedBelongsToTheLifeThatTabCameFrom() {
        let links = [2: BrowserTabLink(1, life: 4), 3: BrowserTabLink(2, life: 7), 5: BrowserTabLink(1, life: 5)]
        XCTAssertEqual(BrowserTabChain.resolved([1, 3], links: links), [3: BrowserTabLink(1, life: 4)])
        XCTAssertEqual(BrowserTabChain.place(openedFrom: 1, life: 4, order: [1, 5, 3, 9], links: links, pinned: 0), 3)
        XCTAssertEqual(BrowserTabChain.followers(of: 1, order: [1, 5, 3, 9], links: links, pinned: 0), 1..<3)
    }

    // MARK: Against a simple model

    /// A tab as a tree: every page belongs to a group, and a group holds the tabs opened in it, oldest first. The newest group
    /// stands nearest to its tab.
    private final class Group { var tabs: [Node] = [] }
    private final class Node {
        let id: Int
        var pages: [(id: Int, group: Group)], at = 0
        var groups: [Group] = [] // Those with tabs, as they stand.
        init(_ id: Int, page: Int) { self.id = id; pages = [(page, Group())] }
        var strip: [Int] { [id] + groups.flatMap { $0.tabs.flatMap(\.strip) } }
    }
    func testAnyWalkKeepsEveryGroupTogether() {
        for seed in 1...400 as ClosedRange<UInt64> {
            var random = CrossingRandom(state: seed), number = 100
            func fresh() -> Int { number += 1; return number }
            let root = Node(1, page: fresh()), limit = random.int(2...7)
            var nodes = [1: root], above: [Int: Node] = [:], order = [1], links: BrowserTabChain.Links<Int> = [:], lives = [1: BrowserTabLives()]
            var steps: [String] = []
            for _ in 0..<60 {
                let node = nodes[order[random.int(0...order.count - 1)]]!, id = node.id, before = node.pages.map(\.id)
                func arrived() { lives[id]!.look(node.pages.map(\.id), at: node.at, before: before, arrived: true) }
                func open(_ page: Int, _ group: Group) {
                    let next = Array((node.pages.prefix(node.at + 1) + [(page, group)]).suffix(limit))
                    node.pages = next; node.at = next.count - 1
                }
                switch random.int(0...99) {
                case ..<40 where order.count < 24:
                    let child = Node(fresh(), page: fresh()), group = node.pages[node.at].group, life = lives[id]!.current
                    if group.tabs.isEmpty { node.groups.insert(group, at: 0) }
                    group.tabs.append(child); nodes[child.id] = child; above[child.id] = node; lives[child.id] = BrowserTabLives()
                    order.insert(child.id, at: BrowserTabChain.place(openedFrom: id, life: life, order: order, links: links, pinned: 0))
                    links[child.id] = BrowserTabLink(id, life: life); steps.append("\(id) opens \(child.id)")
                case 40..<55: lives[id]!.sent(from: node.at); open(fresh(), Group()); arrived(); steps.append("\(id) by hand")
                case 55..<65: open(fresh(), node.pages[node.at].group); arrived(); steps.append("\(id) link")
                case 65..<85: node.at = random.int(0...node.pages.count - 1); arrived(); steps.append("\(id) to \(node.at)")
                case 85..<92:
                    // The app starts again: whatever is open is one old group, and every tab begins a new one.
                    links = BrowserTabChain.resolved(order, links: links).mapValues { BrowserTabLink($0.opener, life: BrowserTabLives.earlier) }
                    for id in order {
                        let node = nodes[id]!, old = Group(), new = Group()
                        lives[id] = BrowserTabLives()
                        old.tabs = node.groups.flatMap(\.tabs); node.groups = old.tabs.isEmpty ? [] : [old]
                        node.pages = node.pages.map { ($0.id, new) }
                    }
                    steps.append("restart")
                default:
                    guard let parent = above[id], let group = parent.groups.first(where: { $0.tabs.contains { $0 === node } }) else { continue }
                    // What it opened takes its place.
                    let children = node.groups.flatMap(\.tabs), place = group.tabs.firstIndex { $0 === node }!
                    group.tabs.replaceSubrange(place...place, with: children); for child in children { above[child.id] = parent }
                    if group.tabs.isEmpty { parent.groups.removeAll { $0 === group } }
                    order.removeAll { $0 == id }; nodes[id] = nil; steps.append("\(id) closes")
                }
                guard order == root.strip else { return XCTFail("seed \(seed): \(order) for \(root.strip) after \(steps.suffix(12))") }
            }
        }
    }
}
