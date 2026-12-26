import WebKit

/// Process-wide cap on resident *tab* pages across both libraries and all windows. Only weak owner
/// references and opaque tab IDs enter this list; history, drafts, URLs, and cookies stay with the owner.
@MainActor final class BrowserPageBudget {
    static let shared = BrowserPageBudget(limit: DeviceBudget.webPages)
    private let limit: Int
    private final class Entry {
        weak var owner: BrowserModel?
        let tab: UUID
        init(_ owner: BrowserModel, _ tab: UUID) { self.owner = owner; self.tab = tab }
    }
    private var use: [Entry] = []
    private var work: Task<Void, Never>?
    private var pending = false, pressure = false
    init(limit: Int) { self.limit = max(1, limit) }

    func touch(_ owner: BrowserModel, tab: UUID) {
        forget(owner, tab: tab)
        use.append(Entry(owner, tab))
        if use.count > limit { schedule() }
    }

    func forget(_ owner: BrowserModel, tab: UUID) {
        use.removeAll { $0.owner == nil || ($0.owner === owner && $0.tab == tab) }
    }

    /// Another page can be loaded without one being put to sleep now, or for the next one that is opened.
    var hasRoom: Bool { use.count + 2 < limit }

    func trim() { pressure = true; schedule() }
    func waitUntilIdle() async { await work?.value }

    private func schedule() {
        pending = true
        guard work == nil else { return }
        work = Task { [weak self] in
            guard let self else { return }
            while pending {
                let urgent = pressure
                pending = false; pressure = false
                await sweep(pressure: urgent)
            }
            work = nil
        }
    }

    // A reselected/moved tab receives a NEW entry. Never evict a stale snapshot after an await.
    private func candidate(_ entry: Entry) -> (BrowserModel, WKWebView)? {
        guard let owner = entry.owner, owner.browsingAvailable, !owner.visibleTabs.contains(entry.tab),
              owner.prompts[entry.tab]?.isEmpty != false, let view = owner.views[entry.tab] else { return nil }
        return (owner, view)
    }

    func sweep(pressure: Bool) async {
        use.removeAll { entry in entry.owner?.views[entry.tab] == nil }
        let snapshot = use
        let target = pressure ? 0 : limit
        guard snapshot.count > target else { return }
        var keep = Set<ObjectIdentifier>(), drafts = Set<ObjectIdentifier>()
        // Most recently used eligible drafts have priority. Ordinary trimming checks just the oldest
        // overflow (+ 3 possible exemptions); memory warnings inspect all eligible background pages.
        let eligible = snapshot.filter { candidate($0) != nil }
        let slice = pressure ? eligible : Array(eligible.prefix(min(eligible.count, snapshot.count - target + 3)))
        let inspection = slice.map { entry -> (Entry, Task<Bool, Never>) in
            (entry, Task { [weak self] in
                guard let (owner, view) = self?.candidate(entry) else { return false }
                if owner.delegates[entry.tab]?.hasDraft == true { return true }
                return await PageTouch.holdsDraft(view)
            })
        }
        for (entry, check) in inspection.reversed() {
            let draft = await check.value
            if draft {
                let key = ObjectIdentifier(entry)
                drafts.insert(key)
                if keep.count < 3 { keep.insert(key) }
            }
        }
        for entry in slice {
            guard use.count > target + keep.count, !keep.contains(ObjectIdentifier(entry)),
                  use.contains(where: { $0 === entry }), let (owner, _) = candidate(entry) else { continue }
            // Remove from THIS budget as well (tests can use an isolated budget).
            forget(owner, tab: entry.tab)
            owner.unloadView(entry.tab, preserveHistory: true, knownDraft: drafts.contains(ObjectIdentifier(entry)))
        }
    }
}
