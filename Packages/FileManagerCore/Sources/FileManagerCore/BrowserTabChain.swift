import Foundation

/// The lives of a tab. Each time its owner sends it somewhere by hand (an address, a search, a bookmark) it begins a new one, and the
/// tabs opened from then on are a group of their own. What a page does itself (a link, a form, a redirect) goes on with the life it
/// began in. Back leads into the earlier life, with its group; Forward into the later one. Nothing of it is saved: after a restart every
/// tab begins again.
public struct BrowserTabLives: Equatable, Sendable {
    private struct Start: Equatable, Sendable { var page: Int, life: Int }
    /// From which page of the tab's history on a life lasts, the first one first. Before them is life 0.
    private var starts: [Start] = []
    /// The place of the open page in the history.
    public private(set) var page = 0
    /// The last number given: none comes twice, or old tabs would join a new group.
    private var last = 0
    /// Sent on its way, and the page is not there yet.
    private var waiting: Int?
    public init() {}
    /// The life of whatever was opened before the app started: no page is in it, so new tabs never join those. They still lead back.
    public static let earlier = -1

    private var settled: Int { starts.last { $0.page <= page }?.life ?? 0 }
    /// The life tabs opened now belong to.
    public var current: Int { waiting ?? settled }
    public var underway: Bool { waiting != nil }

    /// The owner sent it somewhere, from `page` of its history.
    public mutating func sent(from page: Int) {
        if waiting == nil { self.page = max(0, page) }
        last += 1; waiting = last
    }
    /// Nothing came of it: the page that was there stays.
    public mutating func stayed() { waiting = nil }

    /// The history changed from `before` to `now`, whose open page is `page`. `arrived`: a page was loaded, as opposed to one that
    /// only changed its own address.
    public mutating func look<Item: Equatable>(_ now: [Item], at page: Int, before: [Item], arrived: Bool) {
        guard now.indices.contains(page) else { return }
        let fresh = !before.contains(now[page]), life = arrived ? current : settled
        if before != now {
            // A full history loses its first pages, and a new page what lay ahead.
            let first = before.indices.lazy.compactMap { old in now.firstIndex(of: before[old]).map { (old: old, new: $0) } }.first
            let end = now.lastIndex { before.contains($0) } ?? -1
            var kept: [Start] = []
            for start in starts {
                let place = max(0, start.page - (first.map { $0.old - $0.new } ?? 0))
                guard place <= end else { continue }
                if kept.last?.page == place { kept.removeLast() }
                kept.append(Start(page: place, life: start.life))
            }
            starts = kept
        }
        self.page = page
        if arrived { waiting = nil }
        // Whoever led to a new page, it goes on with that life.
        if fresh, settled != life {
            starts.removeAll { $0.page >= page }
            starts.append(Start(page: page, life: life))
        }
    }

    /// The tab wakes up. With the history it had, everything is as it was; without it (nil), or with another one, only the life it is
    /// in goes on: nothing leads back into the others.
    public mutating func woke(at page: Int?) {
        if let page, page == self.page { waiting = nil; return }
        let life = current
        starts = life == 0 ? [] : [Start(page: 0, life: life)]
        self.page = max(0, page ?? 0); waiting = nil
    }
}

/// The tab another one was opened from, and in which of its lives.
public struct BrowserTabLink<ID: Hashable>: Hashable {
    public var opener: ID, life: Int
    public init(_ opener: ID, life: Int = 0) { self.opener = opener; self.life = life }
}
extension BrowserTabLink: Sendable where ID: Sendable {}

/// Tabs opened from links remember the tab they came from, so Back can return to it. `links` may also name tabs that have closed or
/// moved to another window: what was opened from them belongs to where they came from.
public enum BrowserTabChain {
    public typealias Links<ID: Hashable> = [ID: BrowserTabLink<ID>]

    /// The nearest tab before `id` that `accepts` takes, and the life of it that led here.
    private static func step<ID: Hashable>(from id: ID, _ links: Links<ID>, to accepts: (ID) -> Bool) -> BrowserTabLink<ID>? {
        var seen: Set<ID> = [id], current = id
        while let link = links[current], seen.insert(link.opener).inserted {
            if accepts(link.opener) { return link }
            current = link.opener
        }
        return nil
    }
    /// The nearest tab before `id` that is still open.
    public static func origin<ID: Hashable>(of id: ID, links: Links<ID>, open: Set<ID>) -> BrowserTabLink<ID>? { step(from: id, links, to: open.contains) }

    /// Every tab with the tab it came from: only open ones, and never in a circle.
    public static func resolved<ID: Hashable>(_ order: [ID], links: Links<ID>) -> Links<ID> {
        let open = Set(order)
        var result: Links<ID> = [:]
        for id in order {
            guard let found = origin(of: id, links: links, open: open) else { continue }
            var current: ID? = found.opener
            while let step = current, step != id { current = result[step]?.opener }
            if current == nil { result[id] = found }
        }
        return result
    }

    /// The tabs opened from `opener`, in all of its lives, and from those in turn, as they stand right behind it. One the person moved
    /// away no longer counts. Behind the circles stand those of all pinned tabs together.
    public static func followers<ID: Hashable>(of opener: ID, order: [ID], links: Links<ID>, pinned: Int) -> Range<Int> {
        guard let index = order.firstIndex(of: opener) else { return order.count..<order.count }
        let start = max(index + 1, pinned), sources: Set<ID> = index < pinned ? Set(order.prefix(pinned)) : [opener]
        let end = order[start...].firstIndex { step(from: $0, links, to: sources.contains) == nil } ?? order.count
        return start..<end
    }

    /// Where a tab opened from `opener` goes: behind the last one opened in the same life of it (and what that one opened in turn).
    /// The first of a life stands right beside its page.
    public static func place<ID: Hashable>(openedFrom opener: ID, life: Int = 0, order: [ID], links: Links<ID>, pinned: Int) -> Int {
        let followers = followers(of: opener, order: order, links: links, pinned: pinned)
        let last = followers.last { step(from: order[$0], links, to: { $0 == opener })?.life == life }
        return last.map { $0 + 1 } ?? followers.lowerBound
    }

    /// The tab shown once `closing` are gone: the next one opened from the same page, else the page the
    /// closed tab came from, else its neighbour.
    public static func successor<ID: Hashable>(of selected: ID, closing: Set<ID>, order: [ID], links: Links<ID>) -> ID? {
        guard closing.contains(selected) else { return selected }
        guard let index = order.firstIndex(of: selected) else { return order.first { !closing.contains($0) } }
        let next = order[(index + 1)...].first { !closing.contains($0) }
        if let next, let link = links[selected], links[next] == link { return next }
        let open = Set(order).subtracting(closing)
        return origin(of: selected, links: links, open: open)?.opener ?? next ?? order[..<index].last { !closing.contains($0) }
    }
}
